import Foundation
import CortlandCore
import CortlandDaemonProtocol

/// Which repositories have open work, and how many things need the person in
/// each: one queue_overview request that names no folder, for the full-width
/// page and the rail's badge. Like QueuePanelModel it refreshes on
/// `.queueChanged`, and nothing polls.
@MainActor
final class QueueOverviewModel {
    struct Repo: Equatable {
        let root: String
        let needsYou: Int
    }

    var send: QueuePanelModel.Send
    var debounce: TimeInterval = 0.15
    /// The longest a press holds back what a refresh brought, as QueuePanelModel's.
    var holdLimit: TimeInterval = 5
    /// The repositories, the error or `needsYou` changed, or `showAgain` asked.
    var onChange: (() -> Void)?
    /// The same, for the rail's badge: also while a button is held down.
    var onAttention: (() -> Void)?

    /// Shown, or its badge is: refreshes only while either is true.
    var active = false { didSet { wake() } }
    var counting = false { didSet { wake() } }

    private(set) var repos: [Repo] = []
    private(set) var needsYou = 0
    /// Why the last refresh failed; the rest stays as it was.
    private(set) var error = ""
    /// It has been read once.
    private(set) var loaded = false

    private var dirty = true
    private var pendingRefresh = false
    private var asked = 0
    private var shown = 0
    /// A button on the page is held down: a rebuild would take it, and its click, away.
    private(set) var held = false
    private var holds = 0
    private var changedWhileHeld = false
    nonisolated(unsafe) private var observer: NSObjectProtocol?

    init(send: @escaping QueuePanelModel.Send = QueuePanelModel.liveSend) {
        self.send = send
        observer = NotificationCenter.default.addObserver(forName: .queueChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleRefresh() }
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    private func wake() {
        if active || counting, dirty { refresh() }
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
        guard reply["ok"]?.boolValue == true else {
            let said = reply["error"]?.stringValue ?? ""
            let new = said.isEmpty ? "Cortland's daemon didn't answer." : said
            // It has nothing to go by until it's asked again.
            dirty = true
            guard new != error else { return }
            error = new
            return changed()
        }
        let first = !loaded, was = (error, needsYou, repos)
        loaded = true
        error = ""
        let result = reply["result"]?.objectValue ?? [:]
        needsYou = result["needs_you"]?.intValue ?? 0
        repos = (result["repos"]?.arrayValue ?? []).compactMap(\.objectValue).map {
            Repo(root: $0["root"]?.stringValue ?? "", needsYou: $0["needs_you"]?.intValue ?? 0)
        }
        if first || was != (error, needsYou, repos) { changed() }
    }

    private func changed() {
        onAttention?()
        showAgain()
    }

    /// Calls `onChange`, after a press that's on.
    func showAgain() {
        if held { changedWhileHeld = true } else { onChange?() }
    }

    /// The press became a drag: it holds until it's let go, however long that takes.
    func holdOn() {
        setHeld(true)
        holds += 1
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
}
