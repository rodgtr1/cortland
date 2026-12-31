import CortlandCore
import CortlandDaemonProtocol
import Foundation

// The risky change alarm for sessions no window scans (cortland-linux
// docs/cortlandd.md, "Risky Change Alarm"): each turn is scanned as it ends,
// and the warnings are kept, by session, until the session goes. A window
// shows and ignores them over its control channel. No control-socket action
// reads or ignores one, so no agent can.
//
// A window scans its own panes, and sends their warnings (`risk_warnings`) to
// be kept here for when it opens again. While nothing is attached to a pane's
// session, cortlandd scans its turns too, and a turn can change hands: the
// window tells of each it starts (`risk_turn`), and is told of one under way as
// it attaches (`turn` in the answer's `agentState`, `turn_released`). Of a
// pane's warnings, cortlandd looks again only at those in a checkout where it
// scanned the pane itself, never in one that only the window named.
//
// The snapshots are under a ref of cortlandd's own
// (`TurnSnapshots.daemonRefPrefix`), as the window takes its own of a worker
// the agent view shows. git runs off the loop, one job at a time per checkout.

/// A turn to scan when it ends.
final class RiskTurnWatch {
    var root = ""
    /// HEAD at its start; "" with no commits, nil when only its snapshot says.
    var head: String?
    var startedAtMs: Int64 = 0
    /// The window attached to its session has its baseline, and scans it.
    var told = false
    /// Nil until its snapshot is taken, and when that failed.
    var baseline: RiskBaseline?
    var starting = true
    var ended = false

    /// For HandoffState: `{root, head?, startedAtMs, baseline?, ended?}`.
    var json: JSONValue {
        var o: [String: JSONValue] = ["root": .string(root), "startedAtMs": .number(Double(startedAtMs))]
        if let head { o["head"] = .string(head) }
        if let baseline { o["baseline"] = RiskJSON.encode(baseline) }
        if ended { o["ended"] = .bool(true) }
        return .object(o)
    }
}

/// Why a headless session whose program ended is still listed.
enum RiskKeep: String {
    /// Its last turn is being scanned.
    case scanning
    /// It ended with warnings: until they're ignored or undone and someone has looked.
    case warned
}

extension DaemonServer {
    func startRisk() {
        risk.onChange = { [weak self] id in
            // What a window sent isn't sent back: it may have changed there since.
            guard let self, let s = self.sessions[id], self.riskIsOurs(s) else { return }
            self.pushRisk(s)
            self.riskSettle(s)
        }
    }

    private func pushRisk(_ s: Session) {
        pushStateEvent([
            "kind": .string("risk_warnings"),
            "sessionId": .string(s.id),
            "paneId": .string(s.paneId),
            "risk": .object(risk.save(s.id) ?? [:]),
        ])
    }

    /// Its warnings are cortlandd's own: it has no pane, or only the agent
    /// view. Any other's are what a window sent.
    private func riskIsOurs(_ s: Session) -> Bool { s.paneless || s.isHeadless }

    /// Whether cortlandd scans its turns: it has no pane, or only the agent
    /// view, unless that's in a window that does it itself. Or it's a pane's
    /// that nothing is attached to.
    private func scansRisk(_ s: Session) -> Bool {
        guard risk.enabled, riskMayRunGit(s) else { return false }
        if riskIsOurs(s) {
            return s.paneless && ownsChecks(s)
                && !(s.client != nil && windowClient?.closed == false && !windowHeadlessChecks)
        }
        return s.client == nil && s.exit == nil && s.pid > 0
    }

    /// git runs outside its sandbox: only where it can't write git's config.
    private func riskMayRunGit(_ s: Session) -> Bool { s.sandbox?.gitConfigProtected != false }

    /// git jobs in one checkout, in order.
    private func riskQueue(_ root: String) -> DispatchQueue {
        if let queue = riskQueues[root] { return queue }
        let queue = DispatchQueue(label: "cortlandd.risk", qos: .utility)
        riskQueues[root] = queue
        return queue
    }

    private static let riskSnapshots = TurnSnapshots(refPrefix: TurnSnapshots.daemonRefPrefix)

    // MARK: - Turns

    func riskSawState(_ s: Session, from previous: AgentState, to next: AgentState) {
        // As the window's TurnSnapshotService.startsTurn: hook-reported, from done or idle.
        if s.hookAuthoritative, next == .working, previous == .done || previous == .idle {
            s.riskTurn = nil
            if scansRisk(s) { riskTurnStarted(s, isSessionStart: previous == .idle) }
        } else if next == .done || next == .idle {
            s.riskOverAtMs = s.agentStateChangedAtMs
            riskTurnOver(s)
        }
    }

    private func riskTurnStarted(_ s: Session, isSessionStart: Bool = false) {
        guard let pane = UUID(uuidString: s.paneId) else { return }
        let turn = RiskTurnWatch()
        turn.startedAtMs = s.agentStateChangedAtMs
        s.riskTurn = turn
        findRepositoryRootAsync(from: s.checkoutDirectory) { [weak self] root in
            guard let self, self.sessions[s.id] === s else { return }
            guard let root, !root.isEmpty else { return self.riskStartKnown(s, turn) }
            turn.root = root
            self.inBackground(on: self.riskQueue(root), { () -> (snapshot: TurnSnapshot, baseline: RiskBaseline)? in
                guard let snapshot = try? Self.riskSnapshots.takeSnapshot(paneID: pane, repositoryRoot: root, isSessionStart: isSessionStart) else { return nil }
                var baseline = RiskTurn.captureBaseline(root: root)
                baseline.commit = snapshot.commit
                return (snapshot, baseline)
            }) { [weak self] taken in
                if let taken {
                    turn.head = taken.snapshot.head ?? ""
                    turn.baseline = taken.baseline
                } else {
                    DaemonLog.write("risk alarm: no snapshot of \(root), so this turn isn't scanned")
                }
                self?.riskStartKnown(s, turn)
            }
        }
    }

    private func riskStartKnown(_ s: Session, _ turn: RiskTurnWatch) {
        turn.starting = false
        if turn.ended { return riskScan(s, turn) }
        // A window attached meanwhile: it scans the turn now that it can.
        if s.riskTurn === turn, !turn.told, !riskIsOurs(s), s.client != nil { riskReleaseTurn(s, turn) }
    }

    /// Hands a turn under way to the window its session is open in.
    private func riskReleaseTurn(_ s: Session, _ turn: RiskTurnWatch) {
        guard let baseline = turn.baseline, windowClient?.closed == false else { return }
        turn.told = true
        pushStateEvent([
            "kind": .string("turn_released"),
            "sessionId": .string(s.id),
            "paneId": .string(s.paneId),
            "baseline": RiskJSON.encode(baseline),
        ])
    }

    /// A pane's turn that a window started, and goes on with here if it goes.
    /// Where it is, cortlandd sees for itself.
    private func riskTurnBegan(_ s: Session, _ told: [String: JSONValue]) {
        guard !riskIsOurs(s), s.exit == nil, s.agentState == .working || s.agentState == .ready,
              s.riskTurn == nil || s.client != nil,
              let startedAtMs = told["startedAtMs"]?.int64Value, startedAtMs >= s.riskOverAtMs,
              let baseline = told["baseline"].flatMap({ RiskJSON.decode(RiskBaseline.self, $0) }), !baseline.commit.isEmpty
        else { return }
        let turn = RiskTurnWatch()
        turn.startedAtMs = startedAtMs
        turn.baseline = baseline
        turn.told = true
        s.riskTurn = turn
        riskFindRoot(s, turn)
    }

    private func riskFindRoot(_ s: Session, _ turn: RiskTurnWatch) {
        guard riskMayRunGit(s) else { return riskStartKnown(s, turn) }
        findRepositoryRootAsync(from: s.checkoutDirectory) { [weak self] root in
            guard let self, self.sessions[s.id] === s else { return }
            turn.root = root ?? ""
            self.riskStartKnown(s, turn)
        }
    }

    /// `turn` in the answer to a window that attaches: `{state, startedAtMs, baseline?}`.
    func riskTurnUnderWay(_ s: Session) -> [String: JSONValue]? {
        guard let turn = s.riskTurn, !riskIsOurs(s), s.exit == nil, s.agentState == .working || s.agentState == .ready
        else { return nil }
        var o: [String: JSONValue] = ["state": .string(s.agentState.rawValue), "startedAtMs": .number(Double(turn.startedAtMs))]
        if let baseline = turn.baseline { o["baseline"] = RiskJSON.encode(baseline) }
        return o
    }

    /// The turn under way is over, or its program is: scanned here, unless the
    /// window that has it does.
    func riskTurnOver(_ s: Session) {
        guard let turn = s.riskTurn else { return }
        if turn.told, !scansRisk(s) { s.riskTurn = nil } else { riskTurnEnded(s) }
    }

    private func riskTurnEnded(_ s: Session) {
        guard let turn = s.riskTurn else { return }
        s.riskTurn = nil
        turn.ended = true
        s.riskEnded.append(turn)
        s.riskJobs += 1
        if !turn.starting { riskScan(s, turn) }
    }

    /// Whether files changed isn't asked first: hooks aren't in the working tree.
    private func riskScan(_ s: Session, _ turn: RiskTurnWatch) {
        guard sessions[s.id] === s else { return }
        guard risk.enabled, riskMayRunGit(s), !turn.root.isEmpty, let baseline = turn.baseline else { return riskScanned(s, turn) }
        let root = turn.root, known = turn.head
        inBackground(on: riskQueue(root), { () -> RiskTurnScan? in
            guard let head = known ?? Self.riskSnapshots.headOfSnapshot(baseline.commit, repositoryRoot: root),
                  let changes = try? Self.riskSnapshots.changesSinceSnapshot(commit: baseline.commit, repositoryRoot: root)
            else { return nil }
            return RiskTurn.scanTurn(root: root, commit: baseline.commit, head: head, baseline: baseline, changes: changes)
        }) { [weak self] scan in
            guard let self, self.sessions[s.id] === s else { return }
            if let scan {
                s.riskScanned.insert(root)
                self.risk.turnEnded(key: s.id, scan: scan)
                // A pane's: a window that's open adds these to its own.
                if !self.riskIsOurs(s), !scan.findings.isEmpty { self.pushRisk(s) }
            }
            self.riskRecheck(s, except: scan?.commit ?? "") { [weak self] in self?.riskScanned(s, turn) }
        }
    }

    private func riskScanned(_ s: Session, _ turn: RiskTurnWatch) {
        s.riskEnded.removeAll { $0 === turn }
        riskJobDone(s)
    }

    private func riskJobDone(_ s: Session) {
        s.riskJobs -= 1
        guard s.riskJobs == 0, sessions[s.id] === s else { return }
        riskSettle(s)
    }

    /// Drops warnings that were undone since. A window looks at its own panes';
    /// with nothing attached, only where cortlandd scanned the pane itself.
    private func riskRecheck(_ s: Session, except: String = "", then done: @escaping () -> Void) {
        let ours = riskIsOurs(s)
        let groups = (ours || s.client == nil) && riskMayRunGit(s)
            ? risk.rechecks(for: s.id, except: except).filter { ours || s.riskScanned.contains($0.warnings.first?.root ?? "") } : []
        guard let root = groups.first?.warnings.first?.root else { return done() }
        inBackground(on: riskQueue(root), {
            var looked = groups
            for i in looked.indices {
                looked[i].run(changesSince: { try? Self.riskSnapshots.changesSinceSnapshot(commit: $0, repositoryRoot: $1) })
            }
            return looked
        }) { [weak self] looked in
            guard let self, self.sessions[s.id] === s else { return }
            self.risk.apply(looked)
            done()
        }
    }

    // MARK: - Windows

    /// A client attached to the session. Without keepHeadless (Keep as tab)
    /// its turns are the window's from now on, the one under way too, and so are
    /// its warnings: kept here as the window last sent them. Those of a scan
    /// under way still go to it.
    func riskSessionAttached(_ s: Session, keepHeadless: Bool) {
        if keepHeadless {
            if s.exit == nil, !scansRisk(s) { s.riskTurn = nil }  // an older window scans what it shows
            return
        }
        if let turn = s.riskTurn, turn.baseline != nil {
            if s.paneless { riskReleaseTurn(s, turn) }
            turn.told = true  // the answer has it too
        }
        s.riskKeep = nil
    }

    func handleRiskUpdate(kind: String, _ update: [String: JSONValue]) {
        let session = sessions[update["sessionId"]?.stringValue ?? ""]
        switch kind {
        case "risk_warnings":
            guard let session, !riskIsOurs(session), let known = update["risk"]?.objectValue else { return }
            risk.restore(session.id, known)
        case "risk_turn":
            guard let session, let turn = update["turn"]?.objectValue else { return }
            riskTurnBegan(session, turn)
        case "risk_ignore":
            func answer(_ error: String?) {
                var event: [String: JSONValue] = ["kind": .string("risk_answer"), "request": update["request"] ?? .null]
                if let error { event["error"] = .string(error) }
                pushStateEvent(event)
            }
            guard let scope = RiskScope(rawValue: update["scope"]?.stringValue ?? "") else { return answer("unknown choice") }
            let warning: RiskWarning
            do {
                warning = try risk.warning(key: session?.id ?? "", fingerprint: update["id"]?.stringValue ?? "")
            } catch {
                return answer(error.description)
            }
            // Saving waits for the file's lock.
            let store = risk.store
            inBackground({ () -> String? in
                do throws(RiskIgnoreStore.Failure) {
                    try store.add(repository: warning.repository, finding: warning.finding, scope: scope)
                    return nil
                } catch {
                    return error.description
                }
            }) { [weak self] error in
                if error == nil { self?.risk.refilter() }
                answer(error)
            }
        case "risk_recheck":
            guard let session else { return }
            session.riskJobs += 1
            riskRecheck(session) { [weak self] in self?.riskJobDone(session) }
        case "risk_ignores_changed":
            risk.refilter()
        default:
            break
        }
    }

    // MARK: - After the program ends

    /// Called as its program ends, its last turn over: whether the session
    /// and its row stay.
    func riskKeepsEnded(_ s: Session) -> Bool {
        guard s.isHeadless, config.exitedTTL > 0 else { return false }
        s.riskKeep = !risk.shown(s.id).isEmpty ? .warned : s.riskJobs > 0 ? .scanning : nil
        return s.riskKeep != nil
    }

    /// Whether looking at an ended session leaves it: there's something to see to.
    func riskHolds(_ s: Session) -> Bool {
        s.isHeadless && s.riskKeep != nil && (s.riskJobs > 0 || !risk.shown(s.id).isEmpty)
    }

    /// An ended session goes once nothing holds it: at once when its last
    /// turn had no warnings, else when someone has looked.
    private func riskSettle(_ s: Session) {
        guard s.exit != nil, let keep = s.riskKeep, s.riskJobs == 0, sessions[s.id] === s else { return }
        guard risk.shown(s.id).isEmpty else {
            s.riskKeep = .warned
            return
        }
        if keep == .warned, !risk.enabled { return }  // hidden, not dealt with
        if s.riskLooked {
            destroy(s, paneStillOpen: windowClient != nil)
        } else if keep == .scanning {
            s.riskKeep = nil
            pushExited(s, code: s.exit?.code ?? -1)
        }
    }

    // MARK: - Live upgrade

    /// `risk` in HandoffState: each session's as `RiskAlarm.save` has it, plus
    /// `turns` (the one under way, and any not scanned yet), `scanned`, `kept` and `looked`.
    func riskHandoffJSON() -> JSONValue? {
        var out: [String: JSONValue] = [:]
        for s in sessions.values {
            var o = risk.save(s.id) ?? [:]
            let turns = s.riskEnded + (s.riskTurn.map { [$0] } ?? [])
            if !turns.isEmpty { o["turns"] = .array(turns.map(\.json)) }
            if !s.riskScanned.isEmpty { o["scanned"] = .array(s.riskScanned.sorted().map(JSONValue.string)) }
            if let keep = s.riskKeep { o["kept"] = .string(keep.rawValue) }
            if s.riskLooked { o["looked"] = .bool(true) }
            if !o.isEmpty { out[s.id] = .object(o) }
        }
        return out.isEmpty ? nil : .object(out)
    }

    func restoreRisk(_ saved: [String: JSONValue]) {
        for (id, value) in saved {
            guard let s = sessions[id], let o = value.objectValue else { continue }
            if o["warnings"] != nil { risk.restore(id, o) }
            s.riskScanned = Set((o["scanned"]?.arrayValue ?? []).compactMap(\.stringValue))
            s.riskKeep = o["kept"]?.stringValue.flatMap(RiskKeep.init(rawValue:))
            s.riskLooked = o["looked"]?.boolValue == true
            for json in (o["turns"]?.arrayValue ?? []).compactMap(\.objectValue) {
                guard let baseline = json["baseline"].flatMap({ RiskJSON.decode(RiskBaseline.self, $0) }) else {
                    // Its snapshot was still being taken: take it now.
                    if json["ended"]?.boolValue != true, scansRisk(s) { riskTurnStarted(s) }
                    continue
                }
                let turn = RiskTurnWatch()
                turn.root = json["root"]?.stringValue ?? ""
                turn.head = json["head"]?.stringValue
                turn.startedAtMs = json["startedAtMs"]?.int64Value ?? s.agentStateChangedAtMs
                turn.baseline = baseline
                s.riskTurn = turn
                if turn.root.isEmpty { riskFindRoot(s, turn) } else { turn.starting = false }
                if json["ended"]?.boolValue == true || s.exit != nil { riskTurnEnded(s) }
            }
            riskSettle(s)
        }
    }
}
