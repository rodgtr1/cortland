import Foundation
import CortlandCore
import CortlandDaemonProtocol

/// The All list's data: every repository with open work, in one
/// queue_overview request that names no folder, so the focused pane changing
/// asks for nothing. Like QueuePanelModel it refreshes on `.queueChanged`, and
/// nothing polls.
@MainActor
final class QueueOverviewModel {
    var send: QueuePanelModel.Send
    var now: () -> Date = Date.init
    var debounce: TimeInterval = 0.15
    /// The longest a press holds back what a refresh brought, as QueuePanelModel's.
    var holdLimit: TimeInterval = 5
    /// The list, its error or `needsYou` changed.
    var onChange: (() -> Void)?
    /// The same, for the rail's badge.
    var onAttention: (() -> Void)?
    /// What the agent of a unit's fix is doing changed, or nobody knows any more (nil).
    var onFix: (((root: String, unit: String)?) -> Void)?

    /// Shown, or its badge is: refreshes only while either is true.
    var active = false { didSet { wake() } }
    var counting = false { didSet { wake() } }

    private(set) var repos: [QueueNext.OverviewRepo] = []
    private(set) var needsYou = 0
    /// Why the last refresh failed; the list stays as it was.
    private(set) var error = ""
    private(set) var loaded = false

    private var overview: [String: JSONValue] = [:]
    /// What cortlandd last said of the fixes' agents, by root, then unit.
    private var fixes: [String: [String: [String: JSONValue]]] = [:]
    private var dirty = true
    private var pendingRefresh = false
    private var asked = 0
    private var shown = 0
    /// A button in the list is held down: a rebuild would take it, and its click, away.
    private var held = false
    private var holds = 0
    private var changedWhileHeld = false
    nonisolated(unsafe) private var clockTimer: Timer?
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

    init(send: @escaping QueuePanelModel.Send = QueuePanelModel.liveSend, observeEvents: Bool = true) {
        self.send = send
        guard observeEvents else { return }
        observers.append(NotificationCenter.default.addObserver(forName: .queueChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleRefresh() }
        })
        observers.append(NotificationCenter.default.addObserver(forName: .queueDoingChanged, object: nil, queue: .main) { [weak self] n in
            let root = n.object as? String, unit = n.userInfo?["unit"] as? String
            let agent = n.userInfo?["agent"] as? [String: JSONValue] ?? [:]
            MainActor.assumeIsolated { self?.fixEvent(root: root, unit: unit, agent: agent) }
        })
    }

    deinit {
        clockTimer?.invalidate()
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    /// As QueuePanelModel's; no `root` once cortlandd went, no `unit` for a worker's.
    private func fixEvent(root: String?, unit: String?, agent: [String: JSONValue]) {
        guard let root else {
            fixes = [:]
            onFix?(nil)
            return
        }
        guard let unit else { return }
        fixes[root, default: [:]][unit] = agent
        onFix?((root, unit))
    }

    /// What the agent of a fix is at, newer than the list; nil when cortlandd hasn't said.
    func fixAgent(_ root: String, _ unit: String) -> [String: JSONValue]? { fixes[root]?[unit] }

    /// "2 need you"; empty for none.
    var needsText: String { needsYou == 0 ? "" : needsYou == 1 ? "1 needs you" : "\(needsYou) need you" }
    /// No repository has anything open.
    var nothingOpen: Bool { loaded && repos.isEmpty && error.isEmpty }

    private func wake() {
        if active || counting, dirty { refresh() }
        syncClock()
    }

    func scheduleRefresh() {
        dirty = true
        guard active || counting, !pendingRefresh else { return }
        pendingRefresh = true
        DispatchQueue.main.asyncAfter(deadline: .now() + debounce) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pendingRefresh = false
                if self.active || self.counting { self.refresh() }
            }
        }
    }

    func refresh() {
        dirty = false
        asked += 1
        let mine = asked
        send(["action": "queue_overview"]) { [weak self] reply in
            guard let self, mine > self.shown else { return }
            self.shown = mine
            self.apply(QueuePanelModel.json(reply ?? [:]))
        }
    }

    private func apply(_ reply: [String: JSONValue]) {
        let first = !loaded
        loaded = true
        guard reply["ok"]?.boolValue == true else {
            let said = reply["error"]?.stringValue ?? ""
            let new = said.isEmpty ? "Cortland's daemon didn't answer." : said
            // It has nothing to go by until it's asked again.
            dirty = true
            guard first || new != error else { return }
            error = new
            return changed()
        }
        let was = (error, needsYou)
        error = ""
        overview = reply["result"]?.objectValue ?? [:]
        needsYou = overview["needs_you"]?.intValue ?? 0
        let new = list()
        syncClock()
        guard first || was != (error, needsYou) || new != repos else { return }
        repos = new
        changed()
    }

    private func list() -> [QueueNext.OverviewRepo] {
        QueueNext.overviewList(overview, nowMs: Int64(now().timeIntervalSince1970 * 1000))
    }

    private func changed() {
        onAttention?()
        showAgain()
    }

    /// Has the list built anew, after a press that's on.
    func showAgain() {
        if held { changedWhileHeld = true } else { onChange?() }
    }

    /// A button is pressed, or let go: what came meanwhile is shown on the next
    /// turn of the run loop, once the click has been delivered.
    func setHeld(_ on: Bool) {
        guard on != held else { return }
        held = on
        if on {
            holds += 1
            let mine = holds
            DispatchQueue.main.asyncAfter(deadline: .now() + holdLimit) { [weak self] in
                MainActor.assumeIsolated {
                    if let self, self.holds == mine { self.setHeld(false) }
                }
            }
            return
        }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.held, self.changedWhileHeld else { return }
                self.changedWhileHeld = false
                self.onChange?()
            }
        }
    }

    /// Each step's time, and a PR's "Last checked", go on by themselves, with
    /// nothing asked of cortlandd.
    private func syncClock() {
        let ticks = active && (overview["repos"]?.arrayValue ?? []).contains { repo in
            (repo.objectValue?["items"]?.arrayValue ?? []).contains { $0.objectValue?["step"] != nil }
                || (repo.objectValue?["prs"]?.arrayValue ?? []).contains { $0.objectValue?["known"] != nil }
        }
        if ticks && clockTimer == nil {
            clockTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
        } else if !ticks, let timer = clockTimer {
            timer.invalidate()
            clockTimer = nil
        }
    }

    func tick() {
        let new = list()
        guard new != repos else { return }
        repos = new
        changed()
    }
}
