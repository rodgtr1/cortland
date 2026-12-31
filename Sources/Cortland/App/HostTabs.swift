import CortlandDaemonProtocol
import Foundation

/// A remote window's tabs, as its host keeps them (`tab_layout`,
/// SessionList.tabLayouts).
enum HostTabs {
    /// The host's sessions as tabs. Those in a layout share its tab, the
    /// newest layout first when two name one; the others get tabs of their
    /// own. In the order the sessions are listed. A worker with no pane stays
    /// without one.
    static func reopened(_ list: SessionList) -> [TabController.ReopenedTab] {
        let sessions = list.sessions.filter { $0.meta?["headless"]?.boolValue != true }
        let indexes = Dictionary(sessions.enumerated().map { ($1.sessionId, $0) }, uniquingKeysWith: { first, _ in first })
        var used: Set<Int> = []
        var groups: [(first: Int, tab: TabController.ReopenedTab)] = []

        for layout in (list.tabLayouts ?? []).reversed().compactMap(\.objectValue) {
            guard let tree = tree(layout["tree"]) else { continue }
            let named = layout["sessions"]?.objectValue ?? [:]
            var members: [(pane: String, index: Int)] = []
            for pane in tree.paneIDs {
                // Its agent's hooks use the pane id it was started with.
                guard let id = named[pane]?.stringValue, let index = indexes[id], !used.contains(index),
                      sessions[index].meta?["paneId"]?.stringValue?.lowercased() == pane else { continue }
                used.insert(index)
                members.append((pane, index))
            }
            guard let first = members.map(\.index).min() else { continue }
            let active = layout["activePane"]?.stringValue?.lowercased()
            groups.append((first, TabController.ReopenedTab(
                sessions: members.map { sessions[$0.index] },
                activeIndex: members.firstIndex { $0.pane == active } ?? 0,
                customTitle: layout["title"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 },
                tree: tree.pruned(to: Set(members.map(\.pane))),
                id: layout["tabId"]?.stringValue.flatMap(UUID.init(uuidString:))
            )))
        }
        for (index, session) in sessions.enumerated() where !used.contains(index) {
            groups.append((index, TabController.ReopenedTab(sessions: [session])))
        }
        return groups.sorted { $0.first < $1.first }.map(\.tab)
    }

    private static func tree(_ value: JSONValue?) -> PaneLayout? {
        guard let value, let data = try? JSONEncoder().encode(value),
              let tree = try? JSONDecoder().decode(PaneLayout.self, from: data), tree.isValid else { return nil }
        return tree
    }

    /// A tab as the host keeps it: its panes with a session. Empty without any.
    static func layout(of tab: TabModel, split: PaneLayout?) -> [String: JSONValue] {
        var sessions: [String: JSONValue] = [:]
        for pane in tab.panes {
            guard let id = pane.terminalViewController?.savedSession?.id else { continue }
            sessions[pane.id.uuidString.lowercased()] = .string(id)
        }
        guard let tree = split?.pruned(to: Set(sessions.keys))?.rounded,
              let data = try? JSONEncoder().encode(tree),
              let value = try? JSONDecoder().decode(JSONValue.self, from: data) else { return [:] }
        let active = tab.activePane?.id.uuidString.lowercased()
        return [
            "tree": value,
            "activePane": .string(active.flatMap { sessions[$0] == nil ? nil : $0 } ?? tree.paneIDs[0]),
            "title": .string(tab.customTitle ?? ""),
            "sessions": .object(sessions)
        ]
    }
}
