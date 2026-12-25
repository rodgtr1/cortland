import CortlandCore
import Foundation

/// Snapshot of the open tabs/panes, persisted across launches.
nonisolated struct SessionPaneState: Codable, Equatable, Sendable {
    let type: String // "terminal" or "editor"
    let cwd: String?
    /// The absolute path of the file an editor shows.
    let url: String?
    /// The pane's id, so its short id ("#482") and anything addressing it by
    /// id survive a restart. Absent in sessions saved before short ids.
    var id: String? = nil
    /// The pane's name, when it has one.
    var name: String? = nil
    /// The program running in cortlandd, when there is one.
    var session: SavedSession? = nil
    /// How the pane is sandboxed; nil when it isn't. A new shell in its place
    /// is sandboxed too.
    var sandbox: PaneLaunch.SandboxState? = nil

    /// Whether this app can reopen it.
    var isRestorable: Bool {
        type == "terminal" || (type == "editor" && url?.hasPrefix("/") == true)
    }
}

/// What reopening a pane on its cortlandd session needs.
nonisolated struct SavedSession: Codable, Equatable, Sendable {
    /// cortlandd's id for it.
    let id: String
    /// The pane ran a command, rather than a shell.
    var command: Bool? = nil
    /// The pane's agent state (an `AgentState`), unless idle.
    var agentState: String? = nil
    /// The agent's hooks report its state.
    var hooks: Bool? = nil
}

nonisolated struct SessionTabState: Codable, Equatable, Sendable {
    let panes: [SessionPaneState]
    let activePaneIndex: Int
    let customTitle: String?
    /// How the panes are split. Absent for one pane, and in sessions saved
    /// before it was kept: those panes come back side by side.
    var tree: PaneLayout? = nil
}

nonisolated extension SessionTabState {
    /// A `tree` that can't be used reads as none, since an error here would
    /// cost the whole session (`SessionStore.load`).
    init(from decoder: Decoder) throws {
        let tab = try decoder.container(keyedBy: CodingKeys.self)
        let tree = try? tab.decode(PaneLayout.self, forKey: .tree)
        self.init(
            panes: try tab.decode([SessionPaneState].self, forKey: .panes),
            activePaneIndex: try tab.decode(Int.self, forKey: .activePaneIndex),
            customTitle: try tab.decodeIfPresent(String.self, forKey: .customTitle),
            tree: tree?.isValid == true ? tree : nil
        )
    }
}

nonisolated struct SessionState: Codable, Equatable, Sendable {
    let tabs: [SessionTabState]
    let activeTabIndex: Int
}

enum SessionStore {
    static var defaultFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/cortland/session.json")
    }

    static func save(_ state: SessionState, to fileURL: URL = defaultFileURL) {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(state)
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: fileURL, options: .atomic)
        } catch {
            Log.error("failed to save session: \(error)", category: "session")
        }
    }

    /// Nil means "nothing to restore": the file is absent, empty, or holds no
    /// tabs. A file that exists but cannot be read or decoded is a *broken*
    /// session, not a missing one — it is moved aside to session.json.bak first,
    /// so the 60s autosave can't destroy something recoverable. (Same intent as
    /// Config's config.toml.bak.)
    static func load(from fileURL: URL = defaultFileURL) -> SessionState? {
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            // Absent is the ordinary first-launch case and not worth reporting;
            // anything else is a file we can see but cannot read.
            if FileManager.default.fileExists(atPath: fileURL.path) {
                Log.error("failed to read session: \(error)", category: "session")
                backUpBrokenFile(at: fileURL)
            }
            return nil
        }

        guard !data.isEmpty else { return nil }

        do {
            let state = try JSONDecoder().decode(SessionState.self, from: data)
            guard !state.tabs.isEmpty else { return nil }
            return SessionState(tabs: state.tabs.map(withoutUnrestorablePanes), activeTabIndex: state.activeTabIndex)
        } catch {
            Log.error("failed to decode session: \(error)", category: "session")
            backUpBrokenFile(at: fileURL)
            return nil
        }
    }

    /// `tab` without the panes this app can't reopen. A tab with none left
    /// stays, empty, so `activeTabIndex` still counts it.
    private static func withoutUnrestorablePanes(_ tab: SessionTabState) -> SessionTabState {
        let kept = tab.panes.map(\.isRestorable)
        guard kept.contains(false) else { return tab }
        let panes = tab.panes.filter(\.isRestorable)
        return SessionTabState(
            panes: panes,
            activePaneIndex: TabController.savedActivePaneIndex(kept: kept, activePaneIndex: tab.activePaneIndex),
            customTitle: tab.customTitle,
            tree: panes.count > 1 ? tab.tree?.pruned(to: Set(panes.compactMap(\.id))) : nil
        )
    }

    /// Renames the unusable session file aside, replacing any previous backup.
    /// Rename (not copy) so the next save writes a fresh file instead of
    /// overwriting the original.
    private static func backUpBrokenFile(at fileURL: URL) {
        let bakURL = fileURL.appendingPathExtension("bak")
        do {
            try? FileManager.default.removeItem(at: bakURL)
            try FileManager.default.moveItem(at: fileURL, to: bakURL)
            Log.error("moved unusable session to \(bakURL.path)", category: "session")
        } catch {
            Log.error("failed to back up unusable session: \(error)", category: "session")
        }
    }
}
