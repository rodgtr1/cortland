import Foundation
import CortlandCore
import CortlandDaemonProtocol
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
        /// Of turns that began with no window: `goOn`.
        var takenUp: [UUID: RiskBaseline] = [:]
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    /// `[alarm] enabled`: off, no baseline is taken and no turn scanned.
    var enabled: Bool {
        get { state.withLock { $0.enabled } }
        set { state.withLock { $0.enabled = newValue } }
    }

    /// Takes a turn's baseline. Runs git: call it on the snapshot queue,
    /// right after the snapshot.
    @discardableResult
    func capture(paneID: UUID, workingDirectory: String, snapshot: TurnSnapshot) -> RiskBaseline? {
        guard enabled, let root = GitService().repositoryRoot(from: workingDirectory) else { return nil }
        var captured = RiskTurn.captureBaseline(root: root)
        captured.commit = snapshot.commit
        let baseline = captured
        state.withLock { $0.baselines[paneID] = baseline }
        return baseline
    }

    /// The pane's turn under way began before this window had it, with this
    /// baseline: it's scanned from there when it ends (`takeUp`).
    func goOn(paneID: UUID, from baseline: RiskBaseline) {
        state.withLock { $0.takenUp[paneID] = baseline }
    }

    /// The baseline of such a turn, once: it ended, or another began.
    @discardableResult
    func takeUp(paneID: UUID) -> RiskBaseline? {
        state.withLock { $0.takenUp.removeValue(forKey: paneID) }
    }

    func baseline(for paneID: UUID) -> RiskBaseline? {
        state.withLock { $0.baselines[paneID] }
    }

    func remove(paneID: UUID) {
        state.withLock {
            $0.baselines[paneID] = nil
            $0.takenUp[paneID] = nil
        }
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

    /// As `scanTurn`, for a turn that began before this window had it: only its
    /// baseline is known. Whether files changed isn't asked first, as hooks
    /// aren't in the working tree.
    func scanTurn(root: String, from baseline: RiskBaseline) -> RiskTurnScan? {
        let snapshots = TurnSnapshots(refPrefix: TurnSnapshots.windowRefPrefix)
        guard enabled, let head = snapshots.headOfSnapshot(baseline.commit, repositoryRoot: root),
              let changes = try? snapshots.changesSinceSnapshot(commit: baseline.commit, repositoryRoot: root)
        else { return nil }
        return RiskTurn.scanTurn(root: root, commit: baseline.commit, head: head, baseline: baseline, changes: changes)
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
/// scans the agents in this app's panes, keyed by pane id, and has cortlandd
/// keep their warnings for when Cortland opens again. cortlandd scans its
/// workers with no pane (`risk_alarm`): this shows what it tells of them, and
/// asks it to ignore. A remote window has none of that.
@MainActor
final class RiskCenter {
    static let shared = RiskCenter()

    let alarm: RiskAlarm

    /// Sends cortlandd a `WindowUpdate`; nil without one that has the alarm.
    private var send: (([String: JSONValue]) -> Void)?
    /// The workers with no pane whose warnings are cortlandd's, and their sessions.
    private var elsewhere: [UUID: String] = [:]
    /// The other panes' sessions in cortlandd, which keeps their warnings.
    private var sessions: [UUID: String] = [:]
    /// cortlandd has told this window what it kept: from then on, what this
    /// window knows of its panes is newer.
    private var loaded = false
    private var asked: [Int: (String?) -> Void] = [:]
    private var nextRequest = 1
    /// How long cortlandd has to answer. Tests shorten it.
    var answerTimeout: TimeInterval = 8

    init(store: RiskIgnoreStore = RiskIgnoreStore()) {
        alarm = RiskAlarm(store: store)
        alarm.onChange = { [weak self] key in
            MainActor.assumeIsolated {
                if let pane = UUID(uuidString: key) { self?.push(pane) }
            }
            NotificationCenter.default.post(name: .riskWarningsChanged, object: nil)
        }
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

    /// A turn began in one of this window's panes: cortlandd goes on with it if
    /// Cortland quits before it ends.
    func turnStarted(paneID: UUID, at startedAt: Date, baseline: RiskBaseline) {
        guard enabled, elsewhere[paneID] == nil, let session = sessions[paneID] else { return }
        send?(["kind": .string("risk_turn"), "sessionId": .string(session), "turn": .object([
            "state": .string(AgentState.working.rawValue),
            "startedAtMs": .number((startedAt.timeIntervalSince1970 * 1000).rounded()),
            "baseline": RiskJSON.encode(baseline),
        ])])
    }

    /// A pane's turn is under way as this window takes the pane up: `baseline`
    /// is cortlandd's, from the turn's start.
    func turnGoesOn(paneID: UUID, baseline: JSONValue?) {
        guard let baseline = baseline.flatMap({ RiskJSON.decode(RiskBaseline.self, $0) }), !baseline.commit.isEmpty else { return }
        RiskBaselines.shared.goOn(paneID: paneID, from: baseline)
    }

    /// A pane's turn ended: what it found (nil: no snapshot, or nothing
    /// changed), then the older warnings looked at again.
    func turnEnded(paneID: UUID, scan: RiskTurnScan?) {
        if let scan { alarm.turnEnded(key: paneID.uuidString, scan: scan) }
        recheck(paneID: paneID, except: scan?.commit ?? "")
    }

    /// Drops warnings that were undone since, off the main thread.
    func recheck(paneID: UUID, except: String = "") {
        if let session = elsewhere[paneID] {
            send?(["kind": .string("risk_recheck"), "sessionId": .string(session)])
            return
        }
        let groups = alarm.rechecks(for: paneID.uuidString, except: except)
        guard !groups.isEmpty else { return }
        TurnSnapshotService.queue.async {
            var done = groups
            for i in done.indices {
                done[i].run(changesSince: { commit, root in
                    (try? TurnSnapshotService.shared.changesSinceSnapshot(commit: commit, repositoryRoot: root))?.map(\.riskChange)
                })
            }
            DispatchQueue.main.async { self.alarm.apply(done) }
        }
    }

    /// Has cortlandd keep a pane's warnings as they are now. A pane whose
    /// program ended has no session there, and its warnings are only here.
    private func push(_ paneID: UUID) {
        guard enabled, let session = sessions[paneID], let risk = alarm.save(paneID.uuidString) else { return }
        send?(["kind": .string("risk_warnings"), "sessionId": .string(session),
               "paneId": .string(paneID.uuidString.lowercased()), "risk": .object(risk)])
    }

    func paneClosed(_ paneID: UUID) {
        RiskBaselines.shared.remove(paneID: paneID)
        sessions[paneID] = nil
        // The agent view's went, and its worker is cortlandd's still.
        guard elsewhere[paneID] == nil, alarm.knows(paneID.uuidString) else { return }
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

    /// Ignores a warning by its fingerprint, then `done` with the error when
    /// that failed. The warning stays until it's saved.
    func ignore(paneID: UUID, fingerprint: String, scope: RiskScope, done: @escaping (String?) -> Void) {
        if let session = elsewhere[paneID], let send {
            let request = nextRequest
            nextRequest += 1
            asked[request] = done
            send(["kind": .string("risk_ignore"), "request": .number(Double(request)), "sessionId": .string(session),
                  "id": .string(fingerprint), "scope": .string(scope.rawValue)])
            DispatchQueue.main.asyncAfter(deadline: .now() + answerTimeout) { [weak self] in
                self?.answered(request, "cortlandd didn't answer, so it may not have been saved.")
            }
            return
        }
        do {
            try alarm.ignore(key: paneID.uuidString, fingerprint: fingerprint, scope: scope)
        } catch {
            return done(error.description)
        }
        ignoresChangedHere()
        done(nil)
    }

    private func answered(_ request: Int, _ error: String?) {
        guard let done = asked.removeValue(forKey: request) else { return }
        if error == nil {
            alarm.refilter()
            NotificationCenter.default.post(name: .riskWarningsChanged, object: nil)
        }
        done(error)
    }

    private func ignoresChangedHere() {
        send?(["kind": .string("risk_ignores_changed")])
        NotificationCenter.default.post(name: .riskWarningsChanged, object: nil)
    }

    // MARK: - What cortlandd knows

    /// cortlandd has the alarm (`risk_alarm`).
    func connect(send: @escaping ([String: JSONValue]) -> Void) {
        self.send = send
    }

    func disconnect() {
        send = nil
        sessions = [:]
        for request in Array(asked.keys) { answered(request, "Lost the connection to cortlandd, so it may not have been saved.") }
        for pane in Array(elsewhere.keys) { forgetElsewhere(pane) }
    }

    /// The attach snapshot's `sessions`.
    func load(sessions listed: [String: JSONValue], headless: HeadlessWorkers) {
        guard send != nil else { return }
        sessions = [:]
        for pane in elsewhere.keys where headless[pane] == nil { forgetElsewhere(pane) }
        for (id, value) in listed {
            guard let pane = value.objectValue?["paneId"]?.stringValue.flatMap(UUID.init(uuidString:)) else { continue }
            let known = value.objectValue?["risk"]?.objectValue
            if headless[pane]?.sessionID == id {
                elsewhere[pane] = id
                alarm.restore(pane.uuidString, known ?? [:], othersOff: true)
            } else if value.objectValue?["headless"]?.boolValue != true {
                // From before Cortland quit: it has a tab here, or is about to.
                if let known, !loaded || !alarm.knows(pane.uuidString) { alarm.merge(pane.uuidString, known) }
                sessions[pane] = id
                push(pane)
            }
        }
        loaded = true
    }

    /// A state event, once `headless` has it too. `here`: the panes in this window's tabs.
    func apply(_ event: [String: JSONValue], headless: HeadlessWorkers, here: Set<UUID>) {
        guard send != nil else { return }
        let pane = event["paneId"]?.stringValue.flatMap(UUID.init(uuidString:))
        switch event["kind"]?.stringValue {
        case "risk_warnings":
            guard let pane, let session = event["sessionId"]?.stringValue, let risk = event["risk"]?.objectValue else { return }
            if headless[pane]?.sessionID == session {
                elsewhere[pane] = session
                alarm.restore(pane.uuidString, risk, othersOff: true)
            } else if here.contains(pane) || sessions[pane] == session {
                // A turn that ended before the pane was open here, or before it
                // was kept as a tab.
                alarm.merge(pane.uuidString, risk)
            }
        case "turn_released":
            guard let pane else { return }
            turnGoesOn(paneID: pane, baseline: event["baseline"])
        case "risk_answer":
            answered(event["request"]?.intValue ?? 0, event["error"]?.stringValue)
        case "session_opened":
            guard let pane else { return }
            if let worker = headless[pane] {
                elsewhere[pane] = worker.sessionID
            } else {
                // Its pane may have warnings from the program before.
                sessions[pane] = event["sessionId"]?.stringValue
                push(pane)
            }
        case "session_exited", "session_closed":
            if let pane, sessions[pane] == event["sessionId"]?.stringValue { sessions[pane] = nil }
            if let pane, headless[pane] == nil, elsewhere[pane] == event["sessionId"]?.stringValue { forgetElsewhere(pane) }
        default:
            break
        }
    }

    /// A worker with no pane was kept in a tab: its warnings are this window's now.
    func keptHere(_ paneID: UUID) {
        if let session = elsewhere.removeValue(forKey: paneID) { sessions[paneID] = session }
    }

    private func forgetElsewhere(_ pane: UUID) {
        elsewhere[pane] = nil
        guard alarm.knows(pane.uuidString) else { return }
        alarm.forget(pane.uuidString)
        NotificationCenter.default.post(name: .riskWarningsChanged, object: nil)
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
        ignoresChangedHere()
        return nil
    }
}
