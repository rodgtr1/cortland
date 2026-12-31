import Foundation

/// The wording of the alert shown before a close tears panes down: busy agents,
/// editor buffers with unsaved edits, or both in a single prompt. Pure so the
/// rules are unit-testable without a live window — MainWindowController turns it
/// into an NSAlert (see `runConfirmation`).
///
/// The split between the two factories mirrors the two kinds of close:
/// `quit` for the whole window (never gated by `behavior.confirm_close` — it's
/// the last line of defense before the PTYs die), `close` for a pane or tab.
struct CloseConfirmation: Equatable {
    let messageText: String
    let informativeText: String
    /// The button that proceeds and loses the work ("Quit Anyway", "Close").
    let proceedButtonTitle: String
    /// True when the close would discard unsaved editor edits, so the alert
    /// leads with a Save button (Save / Cancel / proceed) instead of the plain
    /// proceed / Cancel pair.
    let offersSave: Bool
    /// The button that quits and ends the sessions `proceedButtonTitle` keeps.
    var endButtonTitle: String?
    /// Return cancels: closing a lead. With unsaved edits it saves, as ever.
    var cancelIsDefault = false

    /// What runs on in cortlandd after quitting.
    struct RunningOn: Equatable {
        /// How many busy panes do.
        let busyPaneCount: Int
        /// Terminals that don't, because they run in the app.
        let inAppPaneCount: Int
        /// How many sessions do: panes' agents, busy or not, and commands,
        /// and the headless workers.
        var sessionCount = 0
        /// Of those, how many are headless workers, with no pane.
        var headlessCount = 0
        /// The agents among the sessions: working, stopped for an approval
        /// or an answer, and idle.
        var workingCount = 0
        var needsYouCount = 0
        var idleCount = 0
        /// How many of the sessions are active queue leads.
        var queueLeadCount = 0
    }

    /// What the active leads in a closing pane or tab lead, less what closes
    /// with them.
    struct Leads: Equatable {
        /// Titles of the queue items in progress, and of those still to start.
        var inProgress: [String] = []
        var toStart: [String] = []
        /// The tasks' workers still at work.
        var taskWorkers: [String] = []
        /// How many of the closing panes lead queue items, and tasks.
        var queueLeadCount = 0
        var taskLeadCount = 0

        var isEmpty: Bool { inProgress.isEmpty && toStart.isEmpty && taskWorkers.isEmpty }

        func title(target: String) -> String {
            let workers = inProgress.count + taskWorkers.count
            if workers == 0 { return "This \(target) leads work that hasn't started" }
            return "This \(target) leads \(workers) active \(workers == 1 ? "worker" : "workers")"
        }

        /// The queue's sentences, then the tasks'.
        var sentences: [String] {
            var out: [String] = []
            if !inProgress.isEmpty {
                out.append("\(list(inProgress)) will keep running, and \(inProgress.count == 1 ? "its" : "their") "
                    + "questions will come to you instead.")
            } else if !toStart.isEmpty {
                out.append("Questions from \(list(toStart)) will come to you instead.")
            }
            if !out.isEmpty {
                out.append(queueLeadCount > 1
                    ? "To make them the leads again, resume their conversations in new panes."
                    : "To make it the lead again, resume its conversation in a new pane.")
            }
            if !taskWorkers.isEmpty {
                let one = taskWorkers.count == 1
                out.append("\(list(taskWorkers)) will keep running, but nobody reads what \(one ? "it reports" : "they report") "
                    + "while \(one ? "its" : "their") \(taskLeadCount > 1 ? "leads are" : "lead is") closed.")
                out.append("\(one ? "Its" : "Their") reports stay in the \(taskLeadCount > 1 ? "tasks' files" : "task's file").")
            }
            return out
        }
    }

    /// "1 agent needs you, 2 are working, and 1 is idle." Empty with no agents.
    static func agentStatesSentence(working: Int, needsYou: Int, idle: Int) -> String {
        var agents: [String] = []
        func add(_ n: Int, _ firstOne: String, _ firstMany: String, _ one: String, _ many: String) {
            guard n > 0 else { return }
            let phrase = agents.isEmpty ? (n == 1 ? firstOne : firstMany) : (n == 1 ? one : many)
            agents.append(phrase.replacingOccurrences(of: "%d", with: "\(n)"))
        }
        add(needsYou, "1 agent needs you", "%d agents need you", "1 needs you", "%d need you")
        add(working, "1 agent is working", "%d agents are working", "1 is working", "%d are working")
        add(idle, "1 agent is idle", "%d agents are idle", "1 is idle", "%d are idle")
        if agents.count > 1 { agents[agents.count - 1] = "and " + agents[agents.count - 1] }
        return agents.isEmpty ? "" : agents.joined(separator: ", ") + "."
    }

    /// Confirmation for quitting with sessions that can run on: keep them or
    /// end them. Nil when there are none, or none is busy and
    /// `confirmSessionClose` (`behavior.confirm_close`) is off.
    static func quitKeepingOrEnding(runningOn: RunningOn?, confirmSessionClose: Bool) -> CloseConfirmation? {
        guard let runningOn, runningOn.sessionCount > 0,
              confirmSessionClose || runningOn.busyPaneCount > 0 else { return nil }
        let one = runningOn.sessionCount == 1
        var sentences = ["\(one ? "It" : "They") can keep running in the background until you open Cortland again."]
        let agents = agentStatesSentence(
            working: runningOn.workingCount, needsYou: runningOn.needsYouCount, idle: runningOn.idleCount
        )
        if !agents.isEmpty { sentences.insert(agents, at: 0) }
        let leads = runningOn.queueLeadCount
        if leads > 0, confirmSessionClose {
            sentences.insert(one ? "It leads queue workers."
                : leads == 1 ? "1 of them leads queue workers." : "\(leads) of them lead queue workers.",
                at: sentences.count - 1)
        }
        let headless = runningOn.headlessCount
        if headless > 0 {
            sentences.insert(headless == runningOn.sessionCount
                ? (one ? "It runs in the background, with no pane." : "They run in the background, with no pane.")
                : (headless == 1 ? "1 runs in the background, with no pane."
                    : "\(headless) run in the background, with no pane."),
                at: sentences.count - 1)
        }
        if runningOn.inAppPaneCount > 0 { sentences.append("Terminals that run in the app end either way.") }
        // Plural even for one: ending ends every session in cortlandd. To end
        // just one, close its tab.
        return CloseConfirmation(
            messageText: one ? "1 session is still running" : "\(runningOn.sessionCount) sessions are still running",
            informativeText: sentences.joined(separator: " "),
            proceedButtonTitle: "Quit and Keep Sessions",
            offersSave: false,
            endButtonTitle: "Quit and End Sessions"
        )
    }

    /// Confirmation for ⌘Q or a window close, where everything every tab holds
    /// goes away, but what `runningOn` counts. Nil when there's nothing to lose.
    static func quit(busyPaneCount: Int, modifiedFileNames: [String], runningOn: RunningOn? = nil) -> CloseConfirmation? {
        guard busyPaneCount > 0 || !modifiedFileNames.isEmpty else { return nil }

        var sentences: [String] = []
        if !modifiedFileNames.isEmpty {
            sentences.append(unsavedSentence(modifiedFileNames))
        }
        if busyPaneCount > 0, let runningOn {
            sentences.append(agentsSentence(busyPaneCount, runningOn: runningOn))
        } else if busyPaneCount > 0 {
            sentences.append("Quitting Cortland will end "
                + (busyPaneCount == 1 ? "this session" : "these sessions")
                + " and any running commands.")
        }
        sentences.append("Quit anyway?")

        let message: String
        if busyPaneCount > 0 {
            message = busyPaneCount == 1 ? "An agent is still working" : "\(busyPaneCount) agents are still working"
        } else {
            message = modifiedFileNames.count == 1
                ? "\(modifiedFileNames[0]) has unsaved changes"
                : "\(modifiedFileNames.count) files have unsaved changes"
        }

        return CloseConfirmation(
            messageText: message,
            informativeText: sentences.joined(separator: " "),
            proceedButtonTitle: "Quit Anyway",
            offersSave: !modifiedFileNames.isEmpty
        )
    }

    /// Confirmation for closing a pane, tab, or window from the UI.
    ///
    /// `confirmSessionClose` is `behavior.confirm_close`, and gates the *session*
    /// half only for both keyboard closes (⌘W / ⇧⌘W) and mouse closes (the tab
    /// or pane X). Unsaved editor edits prompt on every path: they're silent
    /// data loss, not a session the user can restart.
    ///
    /// `terminalPaneCount` is how many of the panes hold a shell, so a pane with
    /// nothing running (a clean editor) needs no confirmation at all.
    ///
    /// With active `leads` among the panes, what closing them means takes the
    /// place of the words about sessions, and of the title unless there are
    /// unsaved edits.
    static func close(target: String,
                      terminalPaneCount: Int,
                      busyPaneCount: Int,
                      modifiedFileNames: [String],
                      confirmSessionClose: Bool,
                      leads: Leads? = nil) -> CloseConfirmation? {
        let confirmsSessions = confirmSessionClose && (terminalPaneCount > 0 || busyPaneCount > 0)
        guard confirmsSessions || !modifiedFileNames.isEmpty else { return nil }

        var sentences: [String] = []
        if !modifiedFileNames.isEmpty {
            sentences.append(unsavedSentence(modifiedFileNames))
        }
        let leads = confirmsSessions && leads?.isEmpty == false ? leads : nil
        if let leads {
            sentences += leads.sentences
        } else if confirmsSessions {
            if busyPaneCount > 0 {
                sentences.append((busyPaneCount == 1
                    ? "An agent is still working here."
                    : "\(busyPaneCount) agents are still working here.")
                    + " Closing will end "
                    + (busyPaneCount == 1 ? "its session" : "their sessions")
                    + " and any running commands.")
            } else {
                let sessions = terminalPaneCount == 1
                    ? "its terminal session"
                    : "its \(terminalPaneCount) terminal sessions"
                sentences.append("Closing will end \(sessions) and any running commands.")
            }
        }

        return CloseConfirmation(
            messageText: modifiedFileNames.isEmpty ? leads?.title(target: target) ?? "Close this \(target)?"
                : "Close this \(target)?",
            informativeText: sentences.joined(separator: " "),
            proceedButtonTitle: "Close",
            offersSave: !modifiedFileNames.isEmpty,
            cancelIsDefault: leads != nil && modifiedFileNames.isEmpty
        )
    }

    /// Confirmation for closing the window, and so quitting, when that leaves
    /// sessions running. It shows when `close` would.
    static func closeWindow(busyPaneCount: Int, modifiedFileNames: [String], runningOn: RunningOn) -> CloseConfirmation {
        var sentences: [String] = []
        if !modifiedFileNames.isEmpty { sentences.append(unsavedSentence(modifiedFileNames)) }
        if busyPaneCount > 0 {
            sentences.append(agentsSentence(busyPaneCount, runningOn: runningOn))
        } else {
            sentences.append("Running commands will keep running in the background"
                + (runningOn.inAppPaneCount > 0 ? ", except in terminals that run in the app." : "."))
        }
        return CloseConfirmation(
            messageText: "Close this window?",
            informativeText: sentences.joined(separator: " "),
            proceedButtonTitle: "Close",
            offersSave: !modifiedFileNames.isEmpty
        )
    }

    /// Confirmation for End All Sessions.
    static func stopAllSessions(count: Int, host: String? = nil) -> CloseConfirmation {
        CloseConfirmation(
            messageText: (count == 1 ? "End 1 session" : "End all \(count) sessions") + (host.map { " on \($0)?" } ?? "?"),
            informativeText: "This ends every agent and command running in cortlandd"
                + (host.map { " on \($0)" } ?? "") + ", including any that no pane shows.",
            proceedButtonTitle: count == 1 ? "End Session" : "End All Sessions",
            offersSave: false
        )
    }

    private static func agentsSentence(_ count: Int, runningOn: RunningOn) -> String {
        let kept = runningOn.busyPaneCount
        let ended = count - kept
        if ended == 0 {
            return (count == 1 ? "The agent" : "The agents") + " will keep running in the background."
        }
        if kept == 0 {
            return "Quitting Cortland will end " + (count == 1 ? "this session." : "these sessions.")
        }
        return "\(kept) will keep running in the background. Quitting Cortland will end the other "
            + (ended == 1 ? "one." : "\(ended).")
    }

    private static func unsavedSentence(_ names: [String]) -> String {
        "Unsaved edits to \(list(names)) will be lost."
    }

    /// "a.txt", "a.txt and b.txt", "a.txt, b.txt, and 2 more".
    private static func list(_ names: [String]) -> String {
        switch names.count {
        case 0: return ""
        case 1: return names[0]
        case 2: return "\(names[0]) and \(names[1])"
        default:
            return "\(names[0]), \(names[1]), and \(names.count - 2) more"
        }
    }
}

extension CloseConfirmation.RunningOn {
    /// Nil when quitting ends everything in `panes`.
    init?(panes: [PaneModel], headless: [HeadlessWorker] = [], config: Config) {
        guard config.sessions?.keepRunningOnQuit ?? true else { return nil }
        self.init(panes: panes, headless: headless)
    }

    /// What in `panes`, and of the `headless` workers, can run on. Nil when
    /// nothing there runs in cortlandd.
    init?(panes: [PaneModel], headless: [HeadlessWorker] = []) {
        let terminals = panes.compactMap(\.terminalViewController)
        guard terminals.contains(where: \.runsInDaemon) || !headless.isEmpty else { return nil }
        busyPaneCount = panes.filter { ($0.agentState == .working || $0.agentState == .ready)
                && $0.terminalViewController?.canRunOnAfterQuit == true }.count
            + headless.filter { $0.state == .working || $0.state == .ready }.count
        headlessCount = headless.count
        let agentStates = panes.filter { $0.agentStartedAt != nil && $0.terminalViewController?.canRunOnAfterQuit == true }
            .map(\.agentState) + headless.map(\.state)
        workingCount = agentStates.filter { $0 == .working }.count
        needsYouCount = agentStates.filter { $0 == .ready }.count
        idleCount = agentStates.count - workingCount - needsYouCount
        sessionCount = terminals.filter(\.canRunOnAfterQuit).count + headlessCount
        inAppPaneCount = terminals.filter { $0.isProcessRunning && !$0.runsInDaemon }.count
    }
}
