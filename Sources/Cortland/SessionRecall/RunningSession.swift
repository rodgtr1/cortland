import Foundation

/// Where a Session Recall pick is still running: a pane of this window, or a
/// headless worker in cortlandd. Resuming it there would start a second copy,
/// so the pick goes to the one running instead.
nonisolated enum RunningSession: Equatable {
    case pane(UUID)
    case headless(UUID)

    /// The one place the session logged at `log` runs, from each pane's (and
    /// headless worker's) reported session log. Nil when none runs it, or when
    /// more than one seems to, so the caller resumes it as before.
    static func find(log: String, sessionLogs: [UUID: String], panes: Set<UUID>, headless: Set<UUID>) -> RunningSession? {
        guard !log.isEmpty else { return nil }
        let wanted = canonical(log)
        let running = sessionLogs.filter { id, path in
            (panes.contains(id) || headless.contains(id)) && canonical(path) == wanted
        }.map(\.key)
        guard running.count == 1, let id = running.first else { return nil }
        return panes.contains(id) ? .pane(id) : .headless(id)
    }

    private static func canonical(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }
}
