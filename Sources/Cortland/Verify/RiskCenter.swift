import Foundation
import CortlandCore
import os

extension Notification.Name {
    /// The risky change alarm's warnings or ignore list changed.
    static let riskWarningsChanged = Notification.Name("CortlandRiskWarningsChanged")
}

extension TurnSnapshotChange {
    /// What the risky change scanner reads.
    nonisolated var riskChange: RiskChange {
        RiskChange(path: path, status: status == .deleted ? .deleted : status == .added ? .added : .modified, diff: diff)
    }
}

/// Each pane's `RiskBaseline`, taken as its turn's snapshot is: what the turn's
/// end compares hooks and remote branches with. Written and read on
/// `TurnSnapshotService.queue`.
nonisolated final class RiskBaselines: Sendable {
    static let shared = RiskBaselines()

    private struct State {
        var enabled = true
        var baselines: [UUID: RiskBaseline] = [:]
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    /// `[alarm] enabled`: off, no baseline is taken and no turn scanned.
    var enabled: Bool {
        get { state.withLock { $0.enabled } }
        set { state.withLock { $0.enabled = newValue } }
    }

    /// Takes a turn's baseline. Runs git: call it on the snapshot queue,
    /// right after the snapshot.
    func capture(paneID: UUID, workingDirectory: String, snapshot: TurnSnapshot) {
        guard enabled, let root = GitService().repositoryRoot(from: workingDirectory) else { return }
        var captured = RiskTurn.captureBaseline(root: root)
        captured.commit = snapshot.commit
        let baseline = captured
        state.withLock { $0.baselines[paneID] = baseline }
    }

    func baseline(for paneID: UUID) -> RiskBaseline? {
        state.withLock { $0.baselines[paneID] }
    }

    func remove(paneID: UUID) {
        _ = state.withLock { $0.baselines.removeValue(forKey: paneID) }
    }

    /// Scans a turn that ended with changes since `snapshot`. Nil when the
    /// alarm is off or the changes can't be read. Runs git: call it on the
    /// snapshot queue.
    func scanTurn(paneID: UUID, root: String, snapshot: TurnSnapshot) -> RiskTurnScan? {
        guard enabled,
              let changes = try? TurnSnapshotService.shared.changesSinceSnapshot(commit: snapshot.commit, repositoryRoot: root)
        else { return nil }
        return RiskTurn.scanTurn(root: root, commit: snapshot.commit, head: snapshot.head ?? "",
                                 baseline: baseline(for: paneID) ?? RiskBaseline(), changes: changes.map(\.riskChange))
    }
}

/// One Agents panel row's warning line: the most serious warning, how many
/// more, and whether any needs the person (all but weakened tests).
struct RiskRowSummary: Equatable {
    let text: String
    let more: Int
    let counts: Bool
    var total: Int { more + 1 }
}

/// The window's side of the risky change alarm (`RiskAlarm`): the warnings on
/// the Agents panel's rows, ignoring them, and the list in Preferences. It
/// scans the agents in this app's panes, keyed by pane id; a worker cortlandd
/// runs with no pane isn't scanned.
@MainActor
final class RiskCenter {
    static let shared = RiskCenter()

    let alarm: RiskAlarm

    init(store: RiskIgnoreStore = RiskIgnoreStore()) {
        alarm = RiskAlarm(store: store)
        alarm.onChange = { _ in NotificationCenter.default.post(name: .riskWarningsChanged, object: nil) }
        NotificationCenter.default.addObserver(forName: .paneDidClose, object: nil, queue: .main) { note in
            guard let pane = note.object as? PaneModel else { return }
            let id = pane.id
            MainActor.assumeIsolated { RiskCenter.shared.paneClosed(id) }
        }
    }

    var enabled: Bool { alarm.enabled }

    /// `[alarm] enabled`.
    func setEnabled(_ on: Bool) {
        RiskBaselines.shared.enabled = on
        alarm.setEnabled(on)
    }

    /// A pane's turn ended: what it found (nil: no snapshot, or nothing
    /// changed), then the older warnings looked at again.
    func turnEnded(paneID: UUID, scan: RiskTurnScan?) {
        if let scan { alarm.turnEnded(key: paneID.uuidString, scan: scan) }
        recheck(paneID: paneID, except: scan?.commit ?? "")
    }

    /// Drops warnings that were undone since, off the main thread.
    func recheck(paneID: UUID, except: String = "") {
        let groups = alarm.rechecks(for: paneID.uuidString, except: except)
        guard !groups.isEmpty else { return }
        TurnSnapshotService.queue.async {
            var done = groups
            for i in done.indices {
                done[i].run(changesSince: { commit, root in
                    (try? TurnSnapshotService.shared.changesSinceSnapshot(commit: commit, repositoryRoot: root))?.map(\.riskChange)
                })
            }
            DispatchQueue.main.async { RiskCenter.shared.alarm.apply(done) }
        }
    }

    func paneClosed(_ paneID: UUID) {
        RiskBaselines.shared.remove(paneID: paneID)
        guard alarm.knows(paneID.uuidString) else { return }
        alarm.forget(paneID.uuidString)
        NotificationCenter.default.post(name: .riskWarningsChanged, object: nil)
    }

    /// Not ignored, most serious first.
    func warnings(paneID: UUID) -> [RiskWarning] { alarm.shown(paneID.uuidString) }

    func fromLastTurn(paneID: UUID, _ w: RiskWarning) -> Bool { alarm.fromLastTurn(paneID.uuidString, w) }

    /// For a row; nil for none.
    func summary(paneID: UUID) -> RiskRowSummary? {
        Self.summary(warnings(paneID: paneID))
    }

    static func summary(_ shown: [RiskWarning]) -> RiskRowSummary? {
        guard let first = shown.first else { return nil }
        return RiskRowSummary(text: first.finding.message, more: shown.count - 1, counts: shown.contains(where: \.countsAsNeedingYou))
    }

    /// Every pane with a warning that needs the person.
    func panesNeedingYou() -> Set<UUID> {
        Set(alarm.keys.compactMap { key in
            alarm.shown(key).contains(where: \.countsAsNeedingYou) ? UUID(uuidString: key) : nil
        })
    }

    /// Ignores a warning by its fingerprint; the error when that failed.
    func ignore(paneID: UUID, fingerprint: String, scope: RiskScope) -> String? {
        do {
            try alarm.ignore(key: paneID.uuidString, fingerprint: fingerprint, scope: scope)
        } catch {
            return error.description
        }
        NotificationCenter.default.post(name: .riskWarningsChanged, object: nil)
        return nil
    }

    /// What's ignored, newest first, or why it can't be read.
    func ignored() -> (list: [(repository: String, ignore: RiskIgnore)], error: String?) { alarm.ignores() }

    /// The error when that failed.
    func removeIgnored(repository: String, id: String) -> String? {
        do {
            try alarm.removeIgnore(repository: repository, id: id)
        } catch {
            return error.description
        }
        NotificationCenter.default.post(name: .riskWarningsChanged, object: nil)
        return nil
    }
}
