import Foundation

/// Which agent `cortland-ctl attention` raises and ⇧⌘J jumps to (Linux's
/// Automation::nextAttentionPane). Pure, so the order is testable without a
/// window.
nonisolated enum AttentionOrder {
    private enum Want { case state(AgentState), failed }

    /// Panes as `next` takes them, in the order given.
    struct Lists {
        var ids: [UUID] = []
        var states: [UUID: AgentState] = [:]
        var failed: Set<UUID> = []

        @MainActor init(_ panes: [PaneModel]) {
            for pane in panes {
                ids.append(pane.id)
                states[pane.id] = pane.agentState
                if pane.failedCommandAttention { failed.insert(pane.id) }
            }
        }
    }

    /// The pane after `from` that most wants the person, wrapping, never
    /// `from` itself, except that from the bar (`cortland-ctl attention`) a
    /// working `from` is raised when no other agent needs anything. From the
    /// bar the buckets go ready, working, failed, done; otherwise ready,
    /// failed, done, working. Nil when nothing wants attention.
    static func next<ID: Hashable>(ids: [ID], states: [ID: AgentState], failed: Set<ID>,
                                   from: ID?, fromBar: Bool) -> ID? {
        guard !ids.isEmpty else { return nil }
        let start = from.flatMap { ids.firstIndex(of: $0) } ?? 0
        let order: [Want] = fromBar
            ? [.state(.ready), .state(.working), .failed, .state(.done)]
            : [.state(.ready), .failed, .state(.done), .state(.working)]
        func wants(_ id: ID, _ what: Want) -> Bool {
            switch what {
            case .failed: return failed.contains(id)
            case .state(let s): return states[id] == s
            }
        }
        for what in order {
            for i in 1...ids.count {
                let id = ids[(start + i) % ids.count]
                if id != from, wants(id, what) { return id }
            }
            if fromBar, case .state(.working) = what, let from, wants(from, what) { return from }
        }
        return nil
    }
}
