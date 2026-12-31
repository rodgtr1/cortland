import CortlandDaemonProtocol
import Foundation

/// What a remote window knows of the others attached to its host, from the
/// attach snapshot and the host's events. All empty with one window attached.
nonisolated struct OtherWindows: Equatable {
    struct Window: Equatable {
        var label: String
        /// The last one somebody typed in or focused.
        var isActive = false
    }

    /// The size another window gave a session.
    struct Size: Equatable {
        var cols: Int
        var rows: Int
        var by: String

        var badge: String { "\(cols)x\(rows), sized by \(by)" }
    }

    /// This window, as the host knows it.
    private let id: String?
    private let label: String?

    private(set) var windows: [Window] = []
    /// Sessions other windows opened that this one hasn't, oldest first.
    private(set) var opened: [SessionInfo] = []
    /// By session, those that another window sizes.
    private(set) var sizes: [String: Size] = [:]

    init(id: String? = nil, label: String? = nil, windows: JSONValue? = nil) {
        (self.id, self.label) = (id, label)
        setWindows(windows)
    }

    /// "2 windows", or nil with no other.
    var summary: String? { windows.isEmpty ? nil : "\(windows.count + 1) windows" }

    var tooltip: String {
        (["Also attached:"] + windows.map { $0.label + ($0.isActive ? " (last active)" : "") }).joined(separator: "\n")
    }

    /// One of the host's events. `here`: the panes in this window's tabs.
    mutating func apply(_ event: [String: JSONValue], here: Set<UUID> = []) {
        let session = event["sessionId"]?.stringValue ?? ""
        switch event["kind"]?.stringValue {
        case "window_list":
            setWindows(event["windows"])
        case "session_opened":
            var meta = event["meta"]?.objectValue ?? [:]
            if let pane = event["paneId"] { meta["paneId"] = pane }
            // One with no pane is in the Agents inbox instead.
            if session.isEmpty || meta["headless"]?.boolValue == true { return }
            if let pane = meta["paneId"]?.stringValue.flatMap(UUID.init(uuidString:)), here.contains(pane) { return }
            add([SessionInfo(sessionId: session, pid: 0, attached: true, exited: false, exitCode: 0, replayBytes: 0,
                             cwd: meta["cwd"]?.stringValue, meta: meta)])
        case "pane_renamed":
            guard let pane = event["paneId"]?.stringValue,
                  let index = opened.firstIndex(where: { $0.meta?["paneId"]?.stringValue == pane }) else { return }
            opened[index].meta?["name"] = event["name"]
        case "session_closed":
            _ = take(session)
            sizes[session] = nil
        case "session_size":
            sizes[session] = size(event)
        default:
            break
        }
    }

    mutating func add(_ sessions: [SessionInfo]) {
        opened += sessions.filter { new in !opened.contains { $0.sessionId == new.sessionId } }
    }

    /// Takes a session off the list, to open it here.
    mutating func take(_ session: String) -> SessionInfo? {
        opened.firstIndex { $0.sessionId == session }.map { opened.remove(at: $0) }
    }

    /// The host is away: what it said last no longer counts. The panes keep
    /// their last screens, at the size those have.
    mutating func hostWentAway() {
        windows = []
        opened = []
    }

    private func isThisOne(id: String?, label: String?) -> Bool {
        if let mine = self.id, let id, !id.isEmpty { return id == mine }
        return label != nil && label == self.label
    }

    private mutating func setWindows(_ list: JSONValue?) {
        var all = (list?.arrayValue ?? []).compactMap(\.objectValue)
        // Once: another one can have the same label.
        if let mine = all.firstIndex(where: { isThisOne(id: $0["windowId"]?.stringValue, label: $0["label"]?.stringValue) }) {
            all.remove(at: mine)
        }
        windows = all.map {
            Window(label: DaemonControlClient.name(of: $0["label"]?.stringValue), isActive: $0["active"]?.boolValue == true)
        }
    }

    /// Nil when this window sizes it, or none does.
    private func size(_ event: [String: JSONValue]) -> Size? {
        let (owner, label) = (event["ownerWindowId"]?.stringValue ?? "", event["ownerLabel"]?.stringValue ?? "")
        guard let cols = event["cols"]?.intValue, let rows = event["rows"]?.intValue, (1...1000).contains(cols), (1...1000).contains(rows),
              !owner.isEmpty || !label.isEmpty, !isThisOne(id: owner, label: label) else { return nil }
        return Size(cols: cols, rows: rows, by: DaemonControlClient.name(of: label))
    }

    /// What a listed session is called: its name, title, program or folder.
    static func title(of session: SessionInfo) -> String {
        func text(_ key: String) -> String? {
            session.meta?[key]?.stringValue.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
        }
        func last(_ path: String?) -> String? { path.map { ($0 as NSString).lastPathComponent }.flatMap { $0.isEmpty ? nil : $0 } }
        return text("name") ?? text("title") ?? last(session.meta?["argv"]?.arrayValue?.first?.stringValue)
            ?? text("command")?.split(separator: " ").first.map(String.init) ?? last(session.cwd) ?? "Terminal"
    }
}

extension Notification.Name {
    /// `RemoteWindow.others` changed: who's attached, what they opened, or a
    /// session's size.
    static let otherWindowsChanged = Notification.Name("CortlandOtherWindowsChanged")
    /// The mode a remote window's host runs its agents under changed.
    static let hostApprovalModeChanged = Notification.Name("CortlandHostApprovalModeChanged")
    /// A pane took up a session that was running, for the first time in this
    /// window. `object` is the `TerminalViewController`.
    static let terminalSessionReopened = Notification.Name("CortlandTerminalSessionReopened")
}
