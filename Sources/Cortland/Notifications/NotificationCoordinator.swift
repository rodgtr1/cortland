import AppKit
import CortlandDaemonProtocol
import CortlandIPCCore
@preconcurrency import UserNotifications

/// What `NotificationCoordinator` needs from the app to build and route
/// notifications, kept as a protocol so the coordinator doesn't reach into
/// `MainWindowController`'s internals. `MainWindowController` conforms.
@MainActor
protocol NotificationCoordinatorHost: AnyObject {
    /// The title to show for a pane's notification (its tab title), or nil if the
    /// pane no longer exists.
    func notificationTabTitle(forPane paneID: UUID) -> String?

    /// Bring Cortland forward and focus the tab + pane. Called ONLY when the user
    /// clicks a notification — the one time activating is the user's intent.
    func focusPaneFromNotification(paneID: UUID)

    /// The same for an edit waiting on an agent with no pane in the window:
    /// the Agents panel, where the edit waits.
    func showApprovalsFromNotification()

    /// The same for a queue item's notification: its worker's pane when there
    /// is one, else `item`, in the queue of the repository at `root`.
    func showQueueItemFromNotification(paneID: UUID?, root: String, item: String)
}

/// Mirrors the app's existing attention signals (agent state transitions, the
/// C2 failed-command mark, long-running command completions, edits waiting for
/// approval, and queue items that need the person) to native macOS notifications. A thin, strictly opt-in
/// bridge: it observes the same `NotificationCenter` events the rest of the app
/// already posts, runs the pure `NotificationsConfig` gate to decide whether to
/// deliver, and drives `UNUserNotificationCenter`. All decision logic lives in
/// `NotificationPolicy` so it can be tested without this plumbing.
///
/// Invariants:
/// - Never notifies while Cortland is frontmost (`NSApp.isActive`).
/// - Never activates or steals focus except on a notification click.
/// - One identifier per pane (or queue item with no pane), so repeats replace rather than stack.
/// - Withdraws a pane's notification when its attention resolves (agent resumed,
///   command mark cleared) or when the user returns to Cortland.
/// - Requests authorization lazily (on first enable / first delivery), never at
///   launch.
@MainActor
final class NotificationCoordinator: NSObject {
    private weak var host: NotificationCoordinatorHost?
    private var config: NotificationsConfig

    /// The system has an app to show notifications for, and it isn't a test.
    private static var canNotify: Bool { Bundle.main.bundleIdentifier != nil && !TestProcess.isRunning }

    /// A notification that shows.
    struct Shown: Equatable {
        var trigger: NotificationTrigger
        var title: String
        var body: String
        /// It's about an edit waiting for approval.
        var isEdit = false
    }

    /// The notification currently showing for each identifier, so a resolution
    /// event knows whether (and what) to withdraw. Keyed by `PaneModel.id`'s
    /// string, `queue:<id>` for a queue item with no pane, or `edit` for an edit
    /// whose hook named no pane.
    private(set) var shown: [String: Shown] = [:]

    /// The trigger behind each.
    var delivered: [String: NotificationTrigger] { shown.mapValues(\.trigger) }

    private let approvals: ApprovalQueue
    /// The edits waiting when the queue last changed, to tell a new one.
    private var knownEdits: Set<UUID> = []

    /// Last agent state we saw per pane. `.paneAgentStateChanged` fires on every
    /// detection, not just changes, so we diff against this to find real
    /// transitions.
    private var lastAgentState: [UUID: AgentState] = [:]

    /// Each pane's most recently finished command, so a failed-command
    /// notification can name the command instead of just the tab. Fed by
    /// `.paneCommandStatusChanged`, which also produces the attention mark.
    private var lastCommandStatus: [UUID: TerminalCommandStatus] = [:]

    /// When Cortland last became inactive; nil while it is frontmost. Drives the
    /// background grace period for completion/failure notifications.
    private var backgroundSince: Date?

    init(host: NotificationCoordinatorHost, config: NotificationsConfig, approvals: ApprovalQueue = .shared) {
        self.host = host
        self.approvals = approvals
        self.knownEdits = Set(approvals.pending.map(\.id))
        self.config = config
        self.backgroundSince = NSApp.isActive ? nil : Date()
        super.init()

        if Self.canNotify {
            UNUserNotificationCenter.current().delegate = self
        }
        observe()
    }

    // MARK: - Config

    /// Swap in a fresh config (config-file reload or a Preferences change). Does
    /// NOT request authorization — that stays a user-initiated action so we never
    /// prompt at launch. See `requestAuthorizationIfNeeded()`.
    func updateConfig(_ newConfig: NotificationsConfig) {
        config = newConfig
    }

    // MARK: - Authorization (lazy, never at launch)

    /// Make sure the user can actually receive notifications, prompting only
    /// when macOS has never asked. Calls back on the main actor with the
    /// effective status: `.notDetermined` resolves to the user's answer to the
    /// system prompt; `.denied` means Cortland is blocked in System Settings and
    /// the caller should point the user there; `.authorized`/`.provisional` need
    /// nothing. Called from a Preferences toggle — a user action, never launch.
    func ensureAuthorization(completion: @escaping @MainActor (UNAuthorizationStatus) -> Void) {
        guard Self.canNotify else { return }
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            switch settings.authorizationStatus {
            case .notDetermined:
                center.requestAuthorization(options: [.alert]) { granted, _ in
                    Task { @MainActor in completion(granted ? .authorized : .denied) }
                }
            default:
                let status = settings.authorizationStatus
                Task { @MainActor in completion(status) }
            }
        }
    }

    // MARK: - Observation

    private func observe() {
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(agentStateChanged(_:)),
                       name: .paneAgentStateChanged, object: nil)
        nc.addObserver(self, selector: #selector(commandAttentionChanged(_:)),
                       name: .paneCommandAttentionChanged, object: nil)
        nc.addObserver(self, selector: #selector(commandStatusChanged(_:)),
                       name: .paneCommandStatusChanged, object: nil)
        nc.addObserver(self, selector: #selector(paneDidClose(_:)),
                       name: .paneDidClose, object: nil)
        nc.addObserver(self, selector: #selector(queueChanged(_:)),
                       name: .queueChanged, object: nil)
        nc.addObserver(self, selector: #selector(pendingApprovalsChanged),
                       name: .pendingApprovalsChanged, object: approvals)
        nc.addObserver(self, selector: #selector(appDidResignActive),
                       name: NSApplication.didResignActiveNotification, object: nil)
        nc.addObserver(self, selector: #selector(appDidBecomeActive),
                       name: NSApplication.didBecomeActiveNotification, object: nil)
    }

    @objc private func agentStateChanged(_ note: Notification) {
        guard let pane = note.object as? PaneModel,
              let newState = note.userInfo?["agentState"] as? AgentState else { return }
        let old = lastAgentState[pane.id] ?? .idle
        lastAgentState[pane.id] = newState
        guard note.userInfo?["recovered"] == nil else { return }

        if let trigger = NotificationTrigger.forAgentTransition(from: old, to: newState) {
            attemptDeliver(trigger, paneID: pane.id)
        } else if let showing = delivered[pane.id.uuidString], showing.isResolvedByAgentTransition(to: newState) {
            withdraw(paneID: pane.id)
        }
    }

    @objc private func commandAttentionChanged(_ note: Notification) {
        guard let pane = note.object as? PaneModel else { return }
        if pane.failedCommandAttention {
            // Deferred one runloop tick: the attention mark and our
            // `lastCommandStatus` are both fed by the same
            // `.paneCommandStatusChanged` post, and observer order is not
            // guaranteed. By the next tick the status observer has definitely
            // run, so the notification can name the command that failed.
            DispatchQueue.main.async { [weak self, weak pane] in
                guard let self, let pane, pane.failedCommandAttention else { return }
                self.attemptDeliver(.commandFailed, paneID: pane.id, status: self.lastCommandStatus[pane.id])
            }
        } else if let showing = delivered[pane.id.uuidString], showing.isResolvedByCommandAttentionClear {
            withdraw(paneID: pane.id)
        }
    }

    @objc private func commandStatusChanged(_ note: Notification) {
        guard let pane = note.object as? PaneModel,
              let status = note.userInfo?["status"] as? TerminalCommandStatus else { return }
        lastCommandStatus[pane.id] = status
        guard config.longRunningCommandQualifies(duration: status.duration) else { return }
        attemptDeliver(.longRunningCommand, paneID: pane.id, status: status)
    }

    @objc private func paneDidClose(_ note: Notification) {
        guard let pane = note.object as? PaneModel else { return }
        lastAgentState[pane.id] = nil
        lastCommandStatus[pane.id] = nil
        withdraw(paneID: pane.id)
    }

    @objc private func queueChanged(_ note: Notification) {
        guard let needs = note.userInfo?["needs"] as? [String: JSONValue], let need = QueueNeed(needs),
              shouldDeliver(.needsInput) else { return }
        shown[need.identifier] = Shown(trigger: .needsInput, title: need.title, body: need.body)
        post(identifier: need.identifier, title: need.title, subtitle: "", body: need.body,
             queue: (note.object as? String ?? "", need.id))
    }

    /// A new edit is announced under its pane's identifier, in place of "waiting
    /// for input". With none of a pane's edits left, its notification goes.
    @objc private func pendingApprovalsChanged() {
        let pending = approvals.pending
        let new = pending.filter { !knownEdits.contains($0.id) }
        knownEdits = Set(pending.map(\.id))

        let waiting = Set(pending.map { Self.identifier(forEditIn: $0.paneID) })
        withdraw(shown.filter { $0.value.isEdit && !waiting.contains($0.key) }.map(\.key))

        for edit in new { deliver(edit) }
    }

    @objc private func appDidResignActive() {
        if backgroundSince == nil { backgroundSince = Date() }
    }

    @objc private func appDidBecomeActive() {
        backgroundSince = nil
        // The user returned, so every pending/delivered notification's attention
        // is resolved — clear the noise without stealing focus (we're already
        // frontmost here).
        withdrawAll()
    }

    // MARK: - Delivery

    private func backgroundedFor() -> TimeInterval? {
        backgroundSince.map { Date().timeIntervalSince($0) }
    }

    private func shouldDeliver(_ trigger: NotificationTrigger) -> Bool {
        config.shouldDeliver(
            trigger,
            appIsActive: NSApp.isActive,
            backgroundedFor: backgroundedFor()
        ) == .deliver
    }

    private func attemptDeliver(_ trigger: NotificationTrigger, paneID: UUID, status: TerminalCommandStatus? = nil) {
        guard shouldDeliver(trigger) else { return }
        guard let tabTitle = host?.notificationTabTitle(forPane: paneID) else { return }
        // While an edit waits in the pane, its notification says so.
        if shown[paneID.uuidString]?.isEdit == true { return }
        if trigger == .needsInput, let edit = approvals.pending.last(where: { $0.paneID == paneID }) {
            deliver(edit)
            return
        }

        let title = title(for: trigger, status: status), body = body(for: trigger, status: status)
        shown[paneID.uuidString] = Shown(trigger: trigger, title: title, body: body)
        post(identifier: paneID.uuidString, title: title, subtitle: tabTitle, body: body)
    }

    private static func identifier(forEditIn paneID: UUID?) -> String { paneID?.uuidString ?? "edit" }

    /// Says `edit` waits for approval.
    private func deliver(_ edit: PendingApproval) {
        guard shouldDeliver(.needsInput) else { return }
        let identifier = Self.identifier(forEditIn: edit.paneID)
        let edited = Shown(trigger: .needsInput, title: "Agent waiting for edit approval",
                           body: (edit.path as NSString).lastPathComponent, isEdit: true)
        shown[identifier] = edited
        post(identifier: identifier, title: edited.title,
             subtitle: edit.paneID.flatMap { host?.notificationTabTitle(forPane: $0) } ?? "", body: edited.body, isEdit: true)
    }

    private func title(for trigger: NotificationTrigger, status: TerminalCommandStatus?) -> String {
        switch trigger {
        case .needsInput: return "Agent waiting for input"
        case .finished: return "Agent finished"
        case .commandFailed: return "Command failed"
        case .longRunningCommand: return (status?.succeeded == false) ? "Command failed" : "Command finished"
        }
    }

    /// The body names the command and its outcome; the tab lives in the
    /// subtitle and the verdict in the title, so neither is repeated here.
    private func body(for trigger: NotificationTrigger, status: TerminalCommandStatus?) -> String {
        switch trigger {
        case .needsInput, .finished:
            return ""
        case .commandFailed, .longRunningCommand:
            guard let status else { return "" }
            var parts: [String] = []
            if let command = status.command { parts.append(Self.truncate(command)) }
            if !status.succeeded { parts.append("exit \(status.exitCode)") }
            if let duration = status.duration { parts.append(Self.durationString(duration)) }
            return parts.joined(separator: " · ")
        }
    }

    private static func truncate(_ command: String, to limit: Int = 80) -> String {
        command.count > limit ? command.prefix(limit - 1) + "…" : command
    }

    private static func durationString(_ duration: TimeInterval) -> String {
        guard duration >= 60 else { return String(format: "%.1fs", duration) }
        return "\(Int(duration) / 60)m \(Int(duration) % 60)s"
    }

    /// Schedule (or replace, since the identifier is per-pane) a system
    /// notification. `queue` is a queue item's repository and id; `isEdit` says
    /// it's about an edit waiting for approval. No sound by default: quiet
    /// hours are macOS Focus/DND's job.
    private func post(identifier: String, title: String, subtitle: String, body: String, queue: (root: String, item: String)? = nil,
                      isEdit: Bool = false) {
        guard Self.canNotify else { return }
        let center = UNUserNotificationCenter.current()
        let content = UNMutableNotificationContent()
        content.title = title
        content.subtitle = subtitle
        content.body = body
        content.sound = nil
        if let queue { content.userInfo = ["queueRoot": queue.root, "queueItem": queue.item] }
        if isEdit { content.userInfo = ["edit": true] }
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)

        center.getNotificationSettings { settings in
            switch settings.authorizationStatus {
            case .authorized, .provisional:
                center.add(request)
            case .notDetermined:
                // Lazy first-delivery authorization — the prompt appears on a real
                // event, never at launch.
                center.requestAuthorization(options: [.alert]) { granted, _ in
                    if granted { center.add(request) }
                }
            default:
                break  // denied — nothing to do
            }
        }
    }

    // MARK: - Withdrawal

    private func withdraw(paneID: UUID) {
        withdraw([paneID.uuidString])
    }

    private func withdrawAll() {
        withdraw(Array(shown.keys))
    }

    private func withdraw(_ identifiers: [String]) {
        let ids = identifiers.filter { shown.removeValue(forKey: $0) != nil }
        guard !ids.isEmpty, Self.canNotify else { return }
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: ids)
        center.removeDeliveredNotifications(withIdentifiers: ids)
    }

    // MARK: - Clicks

    /// Shows what the notification is about. Internal for tests.
    func clicked(identifier: String, queueRoot: String?, queueItem: String = "", isEdit: Bool = false) {
        shown[identifier] = nil
        let paneID = UUID(uuidString: identifier)
        if let queueRoot {
            host?.showQueueItemFromNotification(paneID: paneID, root: queueRoot, item: queueItem)
        } else if isEdit, paneID.flatMap({ host?.notificationTabTitle(forPane: $0) }) == nil {
            host?.showApprovalsFromNotification()
        } else if let paneID {
            host?.focusPaneFromNotification(paneID: paneID)
        }
    }
}

// MARK: - UNUserNotificationCenterDelegate

extension NotificationCoordinator: UNUserNotificationCenterDelegate {
    /// A click: show the pane or the queue (the only time activation is allowed).
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let request = response.notification.request
        let identifier = request.identifier
        let queueRoot = request.content.userInfo["queueRoot"] as? String
        let queueItem = request.content.userInfo["queueItem"] as? String ?? ""
        let isEdit = request.content.userInfo["edit"] as? Bool ?? false
        Task { @MainActor in
            self.clicked(identifier: identifier, queueRoot: queueRoot, queueItem: queueItem, isEdit: isEdit)
        }
        completionHandler()
    }

    /// We only ever deliver while inactive; if the app is frontmost when one is
    /// about to present, suppress the banner (the user is already here).
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([])
    }
}
