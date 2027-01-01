import CortlandCore
import CortlandDaemonProtocol
import Foundation

/// A worker cortlandd runs with no pane (`task spawn --headless`): the Agents
/// inbox lists it, with a hollow dot, until its session ends, or later when
/// it ended with risky change warnings (`ended`).
nonisolated struct HeadlessWorker: Equatable {
    let paneID: UUID
    let sessionID: String
    /// Its `--name`, or "".
    var name = ""
    var cwd = ""
    /// The worktree branch it started in.
    var branch: String?
    /// It runs a command rather than a shell.
    var isCommand = false
    /// How it's sandboxed; nil when it isn't.
    var sandbox: PaneLaunch.SandboxState?
    var state: AgentState = .idle
    var stateChangedAt = Date()
    var startedAt = Date()
    /// Its checks, which cortlandd runs; nil for nothing to show.
    var checks: HeadlessChecksState?
    /// Its program ended, and cortlandd keeps it for its warnings (`kept`).
    var ended = false
}

/// A headless worker's checks as cortlandd tells them (the `checks` of a
/// snapshot entry, or a `headless_checks` event): `{state, tries, root,
/// trigger, reason}`.
nonisolated struct HeadlessChecksState: Equatable {
    /// running, passed, fixing (failed and sent back), failed (nothing more
    /// is sent), approval, error (they can't run: `reason`), stopped.
    var state: String
    var tries = 0
    var root = ""
    var reason = ""

    init(state: String, tries: Int = 0, root: String = "", reason: String = "") {
        self.state = state
        self.tries = tries
        self.root = root
        self.reason = reason
    }

    /// Nil for an empty object (nothing to show) or an unknown state.
    init?(_ object: [String: JSONValue]?) {
        guard let object, let state = object["state"]?.stringValue, !Self.text(state: state, tries: 0).isEmpty else {
            return nil
        }
        self.state = state
        tries = object["tries"]?.intValue ?? 0
        root = object["root"]?.stringValue ?? ""
        reason = object["reason"]?.stringValue ?? ""
    }

    /// The row's line.
    var text: String { Self.text(state: state, tries: tries) }

    static func text(state: String, tries: Int) -> String {
        switch state {
        case "running": return "checks running"
        case "passed": return "checks passed"
        case "fixing": return "checks failed, sent back"
        case "failed": return tries > 1 ? "still failing after \(tries) tries" : "checks failed"
        case "approval": return "checks need approval"
        case "error": return "checks can't run"
        case "stopped": return "checks stopped"
        default: return ""
        }
    }
}

/// The window's list of headless workers, kept from cortlandd's attach
/// snapshot and its state events. Pure, so tests cover it.
nonisolated struct HeadlessWorkers: Equatable {
    /// In the order cortlandd told of them; a snapshot's by session id.
    private(set) var all: [HeadlessWorker] = []

    subscript(paneID: UUID) -> HeadlessWorker? { all.first { $0.paneID == paneID } }

    var paneIDs: Set<UUID> { Set(all.map(\.paneID)) }

    /// Those whose program hasn't ended.
    var running: [HeadlessWorker] { all.filter { !$0.ended } }

    /// The attach snapshot's `sessions`: replaces the list. A session whose
    /// pane is in `here` (a tab of this window's) isn't one.
    mutating func load(sessions: [String: JSONValue], here: Set<UUID> = []) {
        all = sessions.compactMap { sessionID, value -> HeadlessWorker? in
            guard let entry = value.objectValue, entry["headless"]?.boolValue == true,
                  entry["exited"]?.boolValue != true || entry["kept"]?.boolValue == true,
                  var worker = Self.worker(sessionID: sessionID, paneID: entry["paneId"]?.stringValue,
                                           meta: entry["meta"]?.objectValue ?? [:]),
                  !here.contains(worker.paneID) else { return nil }
            Self.applyState(entry, to: &worker)
            worker.checks = HeadlessChecksState(entry["checks"]?.objectValue)
            worker.ended = entry["exited"]?.boolValue == true
            return worker
        }
        .sorted { $0.sessionID < $1.sessionID }
    }

    /// A state event from cortlandd: `session_opened` with `meta.headless`
    /// adds one, `session_exited` (unless it's `kept`) and `session_closed`
    /// take it away, and
    /// `agent_state`, `pane_renamed` and `headless_checks` update it. True
    /// when the list changed.
    mutating func apply(_ event: [String: JSONValue], here: Set<UUID> = []) -> Bool {
        let before = all
        switch event["kind"]?.stringValue {
        case "session_opened":
            guard let meta = event["meta"]?.objectValue, meta["headless"]?.boolValue == true,
                  let sessionID = event["sessionId"]?.stringValue,
                  let worker = Self.worker(sessionID: sessionID, paneID: event["paneId"]?.stringValue, meta: meta),
                  !here.contains(worker.paneID) else { return false }
            if let at = all.firstIndex(where: { $0.paneID == worker.paneID }) {
                all[at] = worker
            } else {
                all.append(worker)
            }
        case "session_exited", "session_closed":
            let sessionID = event["sessionId"]?.stringValue
            if event["kind"]?.stringValue == "session_exited", event["kept"]?.boolValue == true {
                for i in all.indices where all[i].sessionID == sessionID { all[i].ended = true }
                break
            }
            all.removeAll { $0.sessionID == sessionID }
        case "agent_state":
            guard let at = index(event), let state = event["agentState"]?.objectValue else { return false }
            Self.applyState(state, to: &all[at])
        case "pane_renamed":
            guard let at = index(event) else { return false }
            all[at].name = event["name"]?.stringValue ?? ""
        case "headless_checks":
            guard let at = index(event) else { return false }
            all[at].checks = HeadlessChecksState(event["checks"]?.objectValue)
        default:
            return false
        }
        return all != before
    }

    /// It has a pane now (kept as a tab), or cortlandd let it go.
    mutating func remove(paneID: UUID) {
        all.removeAll { $0.paneID == paneID }
    }

    private func index(_ event: [String: JSONValue]) -> Int? {
        guard let paneID = event["paneId"]?.stringValue.flatMap(UUID.init(uuidString:)) else { return nil }
        return all.firstIndex { $0.paneID == paneID }
    }

    private static func worker(sessionID: String, paneID: String?, meta: [String: JSONValue]) -> HeadlessWorker? {
        guard let paneID = (paneID ?? meta["paneId"]?.stringValue).flatMap(UUID.init(uuidString:)) else { return nil }
        var worker = HeadlessWorker(paneID: paneID, sessionID: sessionID)
        worker.name = meta["name"]?.stringValue ?? ""
        worker.cwd = meta["cwd"]?.stringValue ?? ""
        worker.branch = meta["worktreeBranch"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        worker.sandbox = PaneLaunch.SandboxState(meta: meta)
        worker.isCommand = !(meta["argv"]?.arrayValue ?? []).isEmpty || meta["command"]?.stringValue?.isEmpty == false
        if let ms = meta["startedAtMs"]?.doubleValue, ms > 0 {
            worker.startedAt = Date(timeIntervalSince1970: ms / 1000)
        }
        worker.stateChangedAt = worker.startedAt
        return worker
    }

    /// `state` and `changedAtMs`, as in the snapshot and an `agent_state` event.
    private static func applyState(_ object: [String: JSONValue], to worker: inout HeadlessWorker) {
        guard let state = object["state"]?.stringValue.flatMap(AgentState.init(rawValue:)) else { return }
        worker.state = state
        if let ms = object["changedAtMs"]?.doubleValue, ms > 0 {
            worker.stateChangedAt = Date(timeIntervalSince1970: ms / 1000)
        }
    }
}
