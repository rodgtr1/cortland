import CortlandCore
import CortlandDaemonProtocol
import CortlandProof
import CortlandIPCCore
import CortlandTelemetryCore
import Darwin
import Foundation

struct DaemonError: Error, CustomStringConvertible {
    let description: String
}

/// Bytes waiting to be written. Consuming moves an offset and compacts now and
/// then, so a large queue isn't copied on every write.
struct ByteQueue {
    private var bytes = Data()
    private var offset = 0

    var count: Int { bytes.count - offset }
    var isEmpty: Bool { count == 0 }

    mutating func append(_ data: Data) { bytes.append(data) }

    mutating func consume(_ n: Int) {
        offset += n
        if offset == bytes.count {
            bytes = Data()
            offset = 0
        } else if offset > 1 << 20, offset * 2 > bytes.count {
            bytes = Data(bytes.dropFirst(offset))
            offset = 0
        }
    }

    func withUnsafeBytes(_ body: (UnsafeRawBufferPointer) -> Void) {
        bytes.withUnsafeBytes { body(UnsafeRawBufferPointer(rebasing: $0[offset...])) }
    }
}

/// One client connection.
final class Client {
    let fd: Int32
    var decoder = DaemonFrameDecoder()
    var outbox = ByteQueue()
    var handshaked = false
    /// Close once the outbox drains; no more frames are handled.
    var closing = false
    var closed = false
    /// Its end of the socket is closed. It gets nothing more, but what it sent
    /// before (a Kill, say) is still to be read.
    var gone = false
    var sessionId: String?
    /// True once this client attached as the GUI window control channel.
    var isWindowClient = false
    /// False between WindowAttach and sending WindowAttachAck so no StateEvent precedes the ack.
    var windowAcked = false

    init(fd: Int32) {
        self.fd = fd
    }
}

/// One PTY session, live or exited.
final class Session {
    let id: String
    let order: Int
    let spawnCwd: String
    /// 0 once the child has exited.
    var pid: pid_t
    /// -1 once the child has exited.
    var master: Int32
    /// Not reading the PTY, because the client has too much output waiting. The
    /// program then blocks on its full PTY, as it would in any slow terminal.
    var paused = false
    var size: TerminalSize
    var meta: [String: JSONValue]
    var replay: ReplayRing
    /// Every byte of output the session has written, for `pane_read` cursors.
    var totalOutputBytes = 0
    /// Its first pid: a cursor from another session never resolves here.
    let generation: Int
    /// Drawn on the first read of a pane no window shows, until a client
    /// attaches; and to see whether agy's menu is open (`agyMenuOpen`).
    var screen: ScreenReader?
    /// Whether the program asked for bracketed paste, for `pane_run` and mail.
    var pasteMode = BracketedPasteTracker()
    var inputQueue = ByteQueue()
    weak var client: Client?
    /// Its way out, when it's limited to listed hosts.
    var proxy: PaneProxy?
    /// The hosts it refused, for as long as the session is kept, and what it saw
    /// this turn (for a queue worker or reviewer that stops).
    var refusedHosts = RefusedHosts()
    var networkTurn = NetworkTurn()
    /// Set when the child exits with no client attached.
    var exit: (code: Int32, at: Int)?

    // Step 2a: daemon-owned agent state and telemetry.
    var agentState: AgentState = .idle
    var agentStateChangedAtMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    var hookAuthoritative = false
    /// `runsAgent` when a queue's lead was last looked at (`queueLeadSawState`).
    var ranAgent = false
    /// Working, but its screen may come to show a question no hook reports: a
    /// machine reviewer has an approval request, or agy runs a tool. Until the
    /// turn ends (DaemonPromptWatch.swift).
    var gated = false {
        // A window reads its panes' screens itself: this one was only for the watch.
        didSet { if oldValue, !gated, client != nil { screen = nil } }
    }
    /// Prompts on its screen when it was last answered: not new questions.
    var answeredPrompts: Set<String> = []
    var staleHelper = false
    /// What its agent is doing, as its hooks say, and the queue item that's for
    /// (DaemonActivity.swift). Not kept over a takeover.
    var activity = AgentActivity.Tracker()
    var workedItem: QueueItemRef?
    var oscParser = ShellIntegrationParser()
    var telemetry: [String: JSONValue]?
    var telemetryUsage: TranscriptUsage?
    var logPath: String?
    var reportedAgent: String?
    var parkedApprovalCount = 0

    // Step 2b: human typing state for mail delivery safety.
    var typedInput = TypedInput()
    var windowHasUnsentInput: Bool? = nil
    var lastUserInputAt: Int = 0
    /// Brief hold window (ms) after a non-report `.input` frame arrives while a
    /// window is attached so an in-flight `typing_state` on the control channel
    /// can land before mail is delivered. Does not count as unsent input.
    var recentInputHoldUntil: Int = 0
    var mailHeldNoticeShown = false
    /// Mail Cortland typed into the input box and couldn't confirm was sent;
    /// nil when there's none. Later mail never lands on it.
    var mailLeftover: MailLeftover?
    /// Counts up whenever text may have come into its input box, the person's
    /// or mail's: the same number later means none did (`queueUnsentClear`).
    var boxChanges = 0
    /// The agent showed a prompt since its last turn ended: keys may have
    /// answered it (or the next one), so they don't say what its box holds.
    var promptInTurn = false

    /// Started by cortlandd with no pane, and no window has opened it in a
    /// tab since (meta.headless says so only when it was asked for):
    /// cortlandd runs its checks (`ownsChecks`).
    var paneless = false

    // The risky change alarm (DaemonRisk.swift).
    /// The turn under way: cortlandd's to scan, or its window's while one has it.
    var riskTurn: RiskTurnWatch?
    /// When its last turn ended.
    var riskOverAtMs: Int64 = 0
    /// The checkouts cortlandd scanned its turns in.
    var riskScanned: Set<String> = []
    /// Turns that ended and aren't scanned yet.
    var riskEnded: [RiskTurnWatch] = []
    /// Scans and looks again under way.
    var riskJobs = 0
    var riskKeep: RiskKeep?
    /// Someone saw how it ended.
    var riskLooked = false

    /// A window lists it as a worker with no pane.
    var isHeadless: Bool { meta["headless"]?.boolValue == true }

    /// The end of a paneless session's output while no hook has reported,
    /// read for a question it asks first (`noticePromptBeforeHooks`).
    var promptTail = Data()

    var hasForegroundProgram: Bool {
        guard master >= 0, pid > 0 else { return false }
        let group = tcgetpgrp(master)
        return group > 0 && group != pid
    }

    /// Matches today's kernel check (`WorkerDesk.acceptsMessages`): a command pane
    /// whose program is alive, or a foreground process group that is not the shell.
    var acceptsProgramMessages: Bool {
        guard exit == nil, master >= 0, pid > 0 else { return false }
        if isCommandPane { return true }
        if hasForegroundProgram { return true }
        return ProcessQueries.isRunningNonShellCommand(pid)
    }

    var runsAgent: Bool {
        // Ready with no hook to say so is a question on screen (a heuristic,
        // or Claude's trust prompt before its hooks start): typing mail in
        // would answer it, so it waits.
        agentState != .idle && (hookAuthoritative || agentState != .ready) && acceptsProgramMessages
    }

    var hasUnsentInput: Bool {
        mailLeftover != nil || personHasUnsentInput
    }

    /// The person's own unsent text, not mail Cortland left there.
    var personHasUnsentInput: Bool { windowHasUnsentInput ?? !typedInput.isEmpty }

    func isBeingTypedIn(nowMs: Int) -> Bool {
        hasUnsentInput
            || (lastUserInputAt > 0 && nowMs - lastUserInputAt < 1500)
            || nowMs < recentInputHoldUntil
    }

    var repoRoot: String {
        if case .string(let s)? = meta["repoRoot"], !s.isEmpty { return s }
        return ""
    }

    var currentCwd: String {
        let group = master >= 0 ? tcgetpgrp(master) : -1
        let foreground: pid_t? = group > 0 ? group : nil
        if let live = ProcessQueries.workingDirectory(foreground ?? pid), !live.isEmpty {
            return live
        }
        if case .string(let s)? = meta["cwd"], !s.isEmpty { return s }
        return spawnCwd
    }

    var paneId: String {
        if case .string(let s)? = meta["paneId"], !s.isEmpty {
            return UUID(uuidString: s)?.uuidString.lowercased() ?? s
        }
        return id
    }

    var tabId: String {
        if case .string(let s)? = meta["tabId"], !s.isEmpty { return s }
        return ""
    }

    var tabTitle: String {
        if case .string(let s)? = meta["tabTitle"], !s.isEmpty { return s }
        if case .string(let s)? = meta["title"], !s.isEmpty { return s }
        return ""
    }

    var name: String {
        if case .string(let s)? = meta["name"], !s.isEmpty { return s }
        return ""
    }

    /// How it's sandboxed; nil when it isn't.
    var sandbox: PaneLaunch.SandboxState? { PaneLaunch.SandboxState(meta: meta) }

    /// Where git looks for its checkout: a sandboxed one's own workspace
    /// ("" when it has none), since where it says it is may be anywhere.
    var checkoutDirectory: String { sandbox?.root ?? currentCwd }

    /// What its pane was opened to run.
    var launchArgv: [String] { (meta["argv"]?.arrayValue ?? []).compactMap(\.stringValue) }

    var isCommandPane: Bool {
        if case .string(let command)? = meta["command"], !command.isEmpty { return true }
        if case .array(let argv)? = meta["argv"], !argv.isEmpty { return true }
        return false
    }

    func agentStateSnapshot() -> AgentStateSnapshot {
        AgentStateSnapshot(
            state: agentState.rawValue,
            changedAtMs: agentStateChangedAtMs,
            hookAuthoritative: hookAuthoritative,
            staleHelper: staleHelper ? true : nil,
            name: name.isEmpty ? nil : name,
            tabId: tabId.isEmpty ? nil : tabId,
            tabTitle: tabTitle.isEmpty ? nil : tabTitle,
            telemetry: telemetry,
            logPath: logPath,
            agent: reportedAgent,
            hasUnsentInput: hasUnsentInput ? true : nil,
            gated: gated ? true : nil
        )
    }

    init(id: String, order: Int, child: PtySpawn.Child, request: SpawnRequest, replayCapacity: Int) {
        self.id = id
        self.order = order
        spawnCwd = request.cwd
        pid = child.pid
        generation = Int(child.pid)
        master = child.master
        size = TerminalSize(cols: request.cols, rows: request.rows,
                            pixelWidth: request.pixelWidth, pixelHeight: request.pixelHeight)
        meta = request.meta ?? [:]
        replay = ReplayRing(capacity: replayCapacity)
    }

    /// A session another cortlandd handed over (`--takeover`). `master` is -1 for
    /// one whose program had already exited.
    init(adopting id: String, order: Int, spawnCwd: String, pid: pid_t, master: Int32, generation: Int,
         size: TerminalSize, meta: [String: JSONValue], replay: ReplayRing) {
        self.id = id
        self.order = order
        self.spawnCwd = spawnCwd
        self.pid = pid
        self.master = master
        self.generation = generation
        self.size = size
        self.meta = meta
        self.replay = replay
    }
}

/// The daemon: a single-threaded kqueue loop over the listening socket, the
/// clients, the PTY masters and the child processes.
final class DaemonServer {
    struct Configuration {
        var socketPath: String
        var controlSocketPath: String? = nil
        var configPath: String? = nil
        var replayBytes: Int
        /// Milliseconds; 0 discards a session that exits detached.
        var exitedTTL: Int
        /// Milliseconds; 0 never exits.
        var idleTimeout: Int
    }

    static let maxRetainedExited = 64
    /// What an exited session keeps of its replay.
    static let exitedReplayBytes = 256 * 1024
    private static let maxClientOutbox = 32 * 1024 * 1024
    /// Output waiting for a client past which its session's PTY is not read, and
    /// the level at which reading resumes.
    private static let outboxHighWater = 1024 * 1024
    private static let outboxLowWater = 256 * 1024
    private static let maxInputQueue = 64 * 1024 * 1024
    /// Most bytes read from one descriptor per wakeup, so a flood can't starve the rest.
    private static let readBudget = 1024 * 1024
    /// Long enough for a shell on a busy machine to hang up its background jobs,
    /// which are in process groups of their own, so only it can.
    private static let killGraceMs = 2000
    /// How long a hung-up shell's terminal stays open for it to end its jobs.
    private static let hangupGraceMs = 500

    let config: Configuration
    let kq = kqueue()
    /// What background work hands back to the loop (DaemonBackground.swift).
    let background = BackgroundInbox()
    /// What origin and GitHub last said, per repository (DaemonIntegration.swift).
    let integration = IntegrationCache()
    /// Open PR and Update PR: one at a time per repository and branch, by "root\nbranch" (DaemonPublish.swift).
    var refLines: [String: [RefWaiter]] = [:]
    /// When the next round of watching open PRs is due (ms; 0: none).
    var prClockAt: Int64 = 0
    var nextRefToken = 0
    var listenFd: Int32 = -1
    var lockFd: Int32 = -1
    var clients: [Int32: Client] = [:]
    var sessions: [String: Session] = [:]
    var nextOrder = 0
    var readBuffer = [UInt8](repeating: 0, count: 64 * 1024)

    // Step 2a: control socket, window control channel, approvals, waiters, and events.
    var controlListenFd: Int32 = -1
    var ownsControlSocket: Bool { controlListenFd >= 0 }
    var controlClients: [Int32: ControlClient] = [:]
    weak var windowClient: Client?
    var focusedPaneId: String = ""
    var tabTitles: [String: String] = [:]
    var lastAgentEventByPane: [String: [String: JSONValue]] = [:]
    var statusWaiters: [StatusWaiter] = []
    var outputWaiters: [OutputWaiter] = []
    /// When gated sessions' screens are next looked at; nil while there are
    /// none to watch (DaemonPromptWatch.swift).
    var promptWatchAt: Int?
    var pendingPaneRuns: [PendingPaneRun] = []
    var pendingForwards: [Int: PendingForward] = [:]
    var nextForwardReqId = 1
    var approvalConfig = ApprovalConfig()
    /// `[shell]` program, args, integration and default_cwd, for the panes started here.
    var shellProgram = ""
    var shellArgs: [String] = []
    var shellIntegration = true
    var defaultCwd = "~"
    /// `[diff] context_lines`, for the edits `approval_list` shows.
    var diffContextLines = 3
    /// `[tasks] headless_workers`: task workers start with no pane unless asked for one.
    var headlessWorkers = false
    /// `[queue] enabled`: on unless config.toml turns it off.
    var queueEnabled = true
    /// The rest of `[queue]` the runner reads (DaemonQueueRunner.swift).
    var queueSettings = QueueSettings()
    /// Each repository's runner, by its main checkout (DaemonQueueRunner.swift).
    var queueRunners: [String: QueueRunner] = [:]
    /// The repositories with open work, by the same, as last read; those only
    /// here have no runner (DaemonQueueOverview.swift).
    var queueSeen: [String: QueueSeen] = [:]
    /// The fixes started in each repository, by the same: also in those with no
    /// runner (DaemonStartFix.swift).
    var queueFixes: [String: QueueFixes] = [:]
    var queueOverviewLoaded = false
    /// A read of those that changed is set for soon.
    var queueOverviewDue = false
    /// Watching open PRs, by repository, and those waiting for their turn (DaemonIntegration.swift).
    var queuePrWatches: [String: QueuePrWatch] = [:]
    var queuePrLine: [String] = []
    /// One started a moment ago: the next in line waits.
    var queuePrLineWaits = false
    /// queue_overview requests not answered yet, and whether their folders were looked at.
    var queueOverviewWaiting: [Int: (client: ControlClient, looked: Bool)] = [:]
    var queueOverviewAsked = 0
    /// Which panes lead what in each repository's queue, as the window was last told.
    var queueLeadWork: [String: [QueueLeadWork]] = [:]
    /// The titles of each one's unfinished items, by id, read with the leads.
    var queueTitles: [String: [String: String]] = [:]
    /// Repositories whose leads are about to be looked at again.
    var queueLeadsStale: Set<String> = []
    /// When the queue's clock (timeouts, idle workers, gone workers) next
    /// looks; nil while nothing runs.
    var queueClockAt: Int?
    /// When this cortlandd started (or the one it took over from), in ms:
    /// a run started before it lost its worker with the restart.
    var queueSinceMs = currentEpochMs()
    /// The leads started to replace closed ones, by their folder's name, as
    /// long as their panes are open, and whether the next look at them is set
    /// (DaemonQueueNewLead.swift).
    var newLeads: [String: QueueNewLead] = [:]
    var newLeadsWatched = false
    /// The briefs of new leads whose start failed: a pane that opens for one is closed.
    var failedNewLeads: Set<String> = []
    /// Queue work due at a time (ms): a reviewer's pane closing after its verdict.
    var queueLater: [(at: Int, work: () -> Void)] = []
    var sessionAutoApprove = false
    var sessionApprovals: [String: SessionApprovals] = [:]
    var parkedApprovals: [ParkedApproval] = []
    var nextApprovalId = 1
    var telemetryRates: [String: TelemetryRate] = TelemetryRates.defaults
    var loadedConfigPath: String?
    var lastHangupCheckAt = 0

    // Step 2b: single-threaded async git jobs, tasks, agent mail, child waits.
    var asyncGitJobs: [Int: AsyncGitJob] = [:]
    var nextAsyncGitJobId = 1
    var tasks: [String: TaskBoard.Task] = [:]
    var parentOf: [String: String] = [:]
    var evictedTasks: [EvictedTask] = []
    var reloadedTaskDirs: Set<String> = []
    var waitingTasks: [WaitingTask] = []
    var waitingWorkers: [WaitingWorker] = []
    var dirtyTasks: Set<String> = []
    var dirtyTaskFlushAt: Int? = nil
    var mailOutbox: [String: [OutMail]] = [:]
    /// How long mail typed in waits for its Enter, mail waits on the person
    /// before the Queue hears, and Enter waits on the agent to start its turn
    /// (ms). Environment for tests.
    let mailEnterDelayMs = Int(ProcessInfo.processInfo.environment["CORTLAND_DAEMON_MAIL_ENTER_MS"] ?? "") ?? 150
    let mailHumanMs = Int(ProcessInfo.processInfo.environment["CORTLAND_DAEMON_MAIL_HUMAN_MS"] ?? "") ?? 20_000
    let mailConfirmMs = Int(ProcessInfo.processInfo.environment["CORTLAND_DAEMON_MAIL_CONFIRM_MS"] ?? "") ?? 5_000
    var mailCooldownUntil: [String: Int] = [:]
    var pendingMailEnters: [PendingMailEnter] = []
    var childWaiters: [ChildWaiter] = []
    var childEvents: [String: [[String: JSONValue]]] = [:]
    var windowEnv: [String] = []
    /// The PATH the person's shell sets up (readShellPath); "" until it's known.
    var shellPath = ""
    var windowTermProgramVersion: String?
    var windowApprovalModeFilePath: String?
    var windowShimDirectoryPath: String?

    // Checks for sessions with no pane (DaemonChecks.swift).
    var headlessChecksModel: HeadlessChecks?
    /// How forgotten sessions were sandboxed, by pane: checks asked for before
    /// one went still run in its sandbox.
    var closedSandboxes: [String: PaneLaunch.SandboxState] = [:]
    /// Those of `dying`, by pid.
    var dyingSandboxes: [pid_t: (sandbox: PaneLaunch.SandboxState, paneID: String)] = [:]
    /// DaemonAgentFolders.swift: the next look, one under way, and the panes whose
    /// sandbox was still ending.
    var agentFoldersAt = 0
    var agentFoldersBusy = false
    var agyLater: [(rules: [Sandbox.Rule], paneID: String, tries: Int, at: Int)] = []
    /// Each pane's checks as windows were last told, by pane.
    var checksShown: [String: HeadlessChecks.PaneStatus] = [:]
    /// Turns under way in sessions cortlandd checks, by pane.
    var turnWatches: [String: TurnWatch] = [:]
    var nextTurnWatch = 1
    /// Work the checks put off until what's running now is done.
    var checksLater: [() -> Void] = []
    /// config.toml's [verify] table.
    var verifyConfig: VerifyConfig?
    /// config.toml's [sandbox] table.
    var sandboxConfig = SandboxConfig()
    /// By `EgressLoop.descriptor` (`runProxy`).
    var proxyLoops: [Int32: EgressLoop] = [:]
    /// Sessions whose `refused_hosts` event is on its way.
    var refusedToPush: Set<String> = []
    /// Heavy checks: at most `[queue] heavy_checks` at once per repository
    /// (DaemonGate.swift).
    var checkGate = CheckGate()
    /// Each permit's callers, by ticket.
    var gateTickets: [Int: GateTicket] = [:]
    /// Panes in line for a permit with `verify --wait`: kept out of a queue
    /// item's running time.
    var checkWaits: [String: CheckWait] = [:]
    /// The checks panes run themselves, while they run.
    var ownRuns: [Int: OwnRun] = [:]
    var ownRunNext = 0
    /// Items whose `queue_activity` event is on its way.
    var doingToPush: Set<QueueItemRef> = []
    /// The same for a fix's agent, by the unit it fixes, and what the windows
    /// were last told of each.
    var fixesToPush: Set<QueueItemRef> = []
    var fixPushed: [QueueItemRef: [String: JSONValue]] = [:]
    /// The tests or build a worker runs itself, as its item's row was last to
    /// say, and items whose row may have read one since.
    var rowsSay: [QueueItemRef: AgentActivity.Tracker.Doing] = [:]
    var rowsMaySay: Set<QueueItemRef> = []
    /// What the window was last told of each pane's agent (`agent_work`), and
    /// whether the next event is on its way.
    var agentWorkTold: [String: [String: JSONValue]] = [:]
    var agentWorkDue = false
    /// A look for stopped checks is set (`ownChecksWatch`).
    var ownChecksWatched = false
    /// How far a queue worker's checks were, as last pushed, by pane.
    var checksProgress: [String: [String: JSONValue]] = [:]
    /// The attached window leaves headless sessions' checks to cortlandd, even
    /// one it shows (WindowAttach `headlessChecks`).
    var windowHeadlessChecks = false

    // The risky change alarm for sessions with no pane (DaemonRisk.swift).
    lazy var risk = RiskAlarm(store: RiskIgnoreStore(
        path: (daemonHomeDirectory() as NSString).appendingPathComponent(".config/cortland/risk-ignores.json")))
    /// By checkout.
    var riskQueues: [String: DispatchQueue] = [:]

    /// Children whose NOTE_EXIT arrived before waitpid could reap them.
    var unreaped: Set<pid_t> = []
    /// Killed sessions: hung up, then SIGKILLed at `killAt` if still alive. `reaped`
    /// is for the child, which can end before its foreground group; `foreground`
    /// is 0 once that has ended or been killed.
    var dying: [(pid: pid_t, reaped: Bool, foreground: pid_t, killAt: Int, killed: Bool, master: Int32, closeAt: Int)] = []
    private var idleSince: Int?
    var stopping = false
    /// Handed every session to a newer cortlandd (`--takeover`): it exits
    /// without touching them, or the sockets the new one now owns.
    var handedOff = false
    /// A handoff is under way on this connection.
    var handoffInProgress = false
    /// HandoffState's slots for later features (`handoffSlotKeys`): carried
    /// from the daemon this one took over from, and on to the next.
    var handoffSlots: [String: JSONValue] = [:]
    /// Proof sent by panes on no task (DaemonProof.swift), by pane, until
    /// their next turn; a worker's is on its task.
    var paneProofs: [String: JSONObject] = [:]
    /// Proof commands and screenshots being run, by pane and kind.
    var proofRuns: [String: ProofRun] = [:]
    /// Run again: proofs a card asked to have run once more, by pane.
    var proofsAgain: [String: ProofAgain] = [:]
    /// Try it: proof sites running, by pane.
    var proofSites: [String: ProofSiteRun] = [:]

    init(configuration: Configuration) {
        config = configuration
        _ = fcntl(kq, F_SETFD, FD_CLOEXEC)
        startRisk()
    }

    // MARK: - Listening

    func listen() throws {
        let path = config.socketPath
        try checkSocketPath()
        try takeLock(path + ".lock")

        var st = stat()
        if lstat(path, &st) == 0 {
            if let fd = try? DaemonSocket.connect(path) {
                close(fd)
                throw DaemonError(description: "cortlandd is already listening on \(path)")
            }
            guard st.st_mode & S_IFMT == S_IFSOCK else {
                throw DaemonError(description: "refusing to replace \(path): not a socket")
            }
            unlink(path)
        }
        finishListening(try bindListener(at: path))
    }

    func checkSocketPath() throws {
        let path = config.socketPath
        guard path.utf8.count <= DaemonSocket.maxPathBytes else {
            throw DaemonError(description: "socket path is longer than \(DaemonSocket.maxPathBytes) bytes: \(path)")
        }
        try ensurePrivateDirectory((path as NSString).deletingLastPathComponent)
    }

    /// A listening socket bound at `path`, which must not exist.
    func bindListener(at path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw DaemonError(description: "socket() failed: \(describe(errno))") }
        setNonBlockingCloseOnExec(fd)
        // Only around bind: the sessions' children inherit the daemon's umask.
        let mask = umask(0o077)
        let bound = DaemonSocket.withAddress(path) { bind(fd, $0, $1) }
        let bindError = errno
        umask(mask)
        guard bound == 0 else {
            close(fd)
            throw DaemonError(description: "bind(\(path)) failed: \(describe(bindError))")
        }
        chmod(path, 0o600)
        guard Darwin.listen(fd, 64) == 0 else {
            let err = errno
            close(fd)
            unlink(path)
            throw DaemonError(description: "listen() failed: \(describe(err))")
        }
        return fd
    }

    /// Serves `fd`, now bound at the socket path, and the control socket.
    func finishListening(_ fd: Int32) {
        let path = config.socketPath
        listenFd = fd
        watch(listenFd, EVFILT_READ)

        if let controlPath = config.controlSocketPath, !controlPath.isEmpty {
            loadConfig(from: config.configPath)
            startControlSocket(at: controlPath)
        }

        signal(SIGPIPE, SIG_IGN)
        signal(SIGHUP, SIG_IGN)
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            _ = change(UInt(sig), EVFILT_SIGNAL, EV_ADD)
        }
        DaemonLog.write("listening on \(path) (proto v\(DaemonProtocol.protocolVersion), build \(Self.buildId))")
    }

    /// The socket's directory must be this user's alone, or anyone could replace
    /// the socket. Created 0700; an existing one is checked, never chmodded.
    func ensurePrivateDirectory(_ dir: String) throws {
        var st = stat()
        if lstat(dir, &st) != 0 {
            // Only the directory itself is private; a missing parent gets the usual mode.
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            chmod(dir, 0o700)
            guard lstat(dir, &st) == 0 else { throw DaemonError(description: "cannot stat socket directory \(dir)") }
        }
        guard st.st_mode & S_IFMT == S_IFDIR else {
            throw DaemonError(description: "refusing socket directory \(dir): not a directory")
        }
        guard st.st_uid == geteuid() else {
            throw DaemonError(description: "refusing socket directory \(dir): owned by uid \(st.st_uid)")
        }
        guard st.st_mode & (S_IWGRP | S_IWOTH) == 0 else {
            throw DaemonError(description: "refusing socket directory \(dir): writable by other users")
        }
    }

    /// Held for the daemon's lifetime, so a second daemon never unlinks a live
    /// one's socket. A failed connect can't tell: on macOS a full backlog is
    /// refused just like a dead socket. Waits a moment for one that is shutting down.
    func takeLock(_ path: String) throws {
        lockFd = open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard lockFd >= 0 else { throw DaemonError(description: "cannot open \(path): \(describe(errno))") }
        for _ in 0..<60 {  // longer than `shutDown` takes
            if flock(lockFd, LOCK_EX | LOCK_NB) == 0 { return }
            // One that is shutting down has no socket any more.
            if let fd = try? DaemonSocket.connect(config.socketPath) {
                close(fd)
                break
            }
            usleep(50_000)
        }
        throw DaemonError(description: "cortlandd is already running for \(config.socketPath)")
    }

    // MARK: - Event loop

    func run() {
        var events = Array(repeating: kevent(), count: 64)
        readShellPath()
        while true {
            if stopping { break }
            handleTimers()
            if stopping { break }
            var timeout = timespec()
            let wait = nextTimeout()
            if let wait { timeout = timespec(tv_sec: wait / 1000, tv_nsec: (wait % 1000) * 1_000_000) }
            let n = withUnsafePointer(to: timeout) {
                kevent(kq, nil, 0, &events, Int32(events.count), wait == nil ? nil : $0)
            }
            for event in events.prefix(Int(max(n, 0))) where !handedOff { handle(event) }
        }
        shutDown()
    }

    private func handle(_ event: kevent) {
        switch Int32(event.filter) {
        case EVFILT_SIGNAL:
            DaemonLog.write("stopping on signal \(event.ident)")
            stopping = true
        case EVFILT_PROC:
            let pid = pid_t(event.ident)
            if !handleGitChildExited(pid) {
                childExited(pid)
            }
        case EVFILT_READ:
            let fd = Int32(event.ident)
            if handleGitPipeReadable(fd) { break }
            else if fd == listenFd { acceptClients() }
            else if fd == controlListenFd { acceptControlClients() }
            else if let client = clients[fd] { read(client) }
            else if let control = controlClients[fd] { readControl(control) }
            else if let session = session(master: fd) { _ = readOutput(session) }
            else if let loop = proxyLoops[fd] { loop.step() }
        case EVFILT_USER:
            runBackgroundDone()
        case EVFILT_WRITE:
            let fd = Int32(event.ident)
            if let client = clients[fd] { flush(client) }
            else if let control = controlClients[fd] { flushControl(control) }
            else if let session = session(master: fd) { flushInput(session) }
        default:
            break
        }
    }

    private func session(master fd: Int32) -> Session? {
        sessions.values.first { $0.master == fd }
    }

    private func handleTimers() {
        for pid in unreaped { childExited(pid) }
        reapDying()
        pruneExited()
        handleControlTimers()
        handleTaskTimers()
        handleGitTimers()
        gateExpire()
        runChecksLater()
        queueClockTick()
        queueRunLater()
        agentFoldersTick()

        // Idle exit rule: control-socket connections do NOT keep cortlandd alive,
        // while sessions, PTY/WindowAttach clients, dying children, parked
        // approvals and checks under way DO.
        guard sessions.isEmpty, clients.isEmpty, dying.isEmpty, parkedApprovals.isEmpty, checksIdle else {
            idleSince = nil
            return
        }
        let since = idleSince ?? now()
        idleSince = since
        if config.idleTimeout > 0, now() - since >= config.idleTimeout {
            acceptClients()  // one may have connected just now
            guard clients.isEmpty else { return }
            DaemonLog.write("idle, exiting")
            stopping = true
        }
    }

    /// Milliseconds until `handleTimers` has something to do, or nil for never.
    private func nextTimeout() -> Int? {
        var waits: [Int] = []
        if !unreaped.isEmpty || !dying.isEmpty { waits.append(10) }
        if let oldest = sessions.values.compactMap({ $0.exit?.at }).min() {
            // At most a minute at a time: the wait does not advance during system sleep.
            waits.append(min(oldest + config.exitedTTL - now(), 60_000))
        }
        if let controlWait = nextControlTimeout() { waits.append(controlWait) }
        if let taskWait = nextTaskTimeout() { waits.append(taskWait) }
        if let gitWait = nextGitTimeout() { waits.append(gitWait) }
        if !checksLater.isEmpty { waits.append(0) }
        if let gateAt = checkGate.nextDeadline { waits.append(gateAt - now() + 5) }
        if let queueAt = queueClockAt { waits.append(queueAt - now()) }
        if let laterAt = queueLater.map(\.at).min() { waits.append(laterAt - now()) }
        waits.append(nextAgentFoldersTimeout())
        if let idleSince, config.idleTimeout > 0 { waits.append(idleSince + config.idleTimeout - now()) }
        return waits.min().map { max($0, 0) }
    }

    private func shutDown() {
        if handedOff { return finishHandoff() }
        headlessChecksModel?.stopAll("cortlandd shutting down")
        flushDirtyTasks()
        stopControlSocket()
        cancelAllGitJobs()
        // Unlinked while the lock is still held, so this can't be a successor's socket.
        unlink(config.socketPath)
        close(listenFd)
        for client in Array(clients.values) { closeNow(client) }
        // Their panes can come back with the next cortlandd, so no worker is recorded as closed.
        for session in Array(sessions.values) { destroy(session, paneStillOpen: true) }
        let deadline = now() + Self.killGraceMs + 500
        while !dying.isEmpty, now() < deadline {
            usleep(10_000)
            reapDying()
        }
        // The next cortlandd needn't wait for the push too.
        if lockFd >= 0 {
            close(lockFd)
            lockFd = -1
        }
        background.publishing.wait()
    }

    // MARK: - Clients

    private func acceptClients() {
        while true {
            let fd = accept(listenFd, nil, nil)
            if fd < 0 {
                if errno == EINTR || errno == ECONNABORTED { continue }
                return
            }
            guard DaemonSocket.peerIsSameUser(fd) else {
                DaemonLog.write("refused a connection from another user")
                close(fd)
                continue
            }
            // Only Cortland's own windows and daemons talk here. A sandboxed
            // pane's profile denies it this path; this holds whatever the path.
            if !SandboxCaller.selfSandboxed, SandboxCaller.isSandboxed(pid: Self.peerPid(of: fd)) {
                DaemonLog.write("refused a connection from a sandboxed process")
                close(fd)
                continue
            }
            setNonBlockingCloseOnExec(fd)
            clients[fd] = Client(fd: fd)
            idleSince = nil
            watch(fd, EVFILT_READ)
        }
    }

    private func read(_ client: Client) {
        var ended = false
        var budget = Self.readBudget
        while budget > 0 {
            let n = Darwin.read(client.fd, &readBuffer, readBuffer.count)
            if n > 0 {
                client.decoder.append(Data(readBuffer[..<n]))
                budget -= n
                continue
            }
            if n < 0, errno == EINTR { continue }
            if n < 0, errno == EAGAIN { break }
            ended = true
            break
        }
        // Frames sent just before the client closed still count.
        do {
            while !client.closed, !client.closing, let frame = try client.decoder.next() { handle(frame, from: client) }
        } catch {
            send(.error("invalid frame"), to: client)
            closeWhenFlushed(client)
        }
        if ended { closeNow(client) }
    }

    func send(_ message: DaemonMessage, to client: Client) {
        guard !client.closed, !client.gone else { return }
        guard let bytes = try? message.encoded() else {
            DaemonLog.write("dropped a message too large to send")
            return
        }
        if !client.outbox.isEmpty, client.outbox.count + bytes.count > Self.maxClientOutbox {
            DaemonLog.write("closing a client that stopped reading")
            closeNow(client)
            return
        }
        let wasEmpty = client.outbox.isEmpty
        client.outbox.append(bytes)
        if wasEmpty { flush(client) }
    }

    private func flush(_ client: Client) {
        let error = writeQueue(&client.outbox, to: client.fd)
        if let error, error != EAGAIN {
            // Nothing more can be sent. Reading what it sent finds the end of
            // file and closes it.
            client.gone = true
            client.outbox = ByteQueue()
            unwatch(client.fd, EVFILT_WRITE)
            if let session = attachedSession(client), session.client === client { release(session) }
        }
        if client.closing, client.outbox.isEmpty {
            closeNow(client)
        } else if let session = attachedSession(client) {
            updateFlow(session)
        }
    }

    private func closeWhenFlushed(_ client: Client) {
        guard !client.closed else { return }
        client.closing = true
        if client.outbox.isEmpty { closeNow(client) } else { unwatch(client.fd, EVFILT_READ) }
    }

    func closeNow(_ client: Client) {
        guard !client.closed else { return }
        client.closed = true
        if client.isWindowClient { onWindowClientDisconnected(client) }
        detach(client)
        clients[client.fd] = nil
        close(client.fd)
    }

    func detach(_ client: Client) {
        if let session = attachedSession(client), session.client === client { release(session) }
        client.sessionId = nil
    }

    /// Leaves the session with no client, so its PTY is read again.
    private func release(_ session: Session) {
        session.client = nil
        updateFlow(session)
    }

    // MARK: - Frames

    private func handle(_ frame: DaemonFrame, from client: Client) {
        if frame.frameType == .hello {
            handleHello(frame, from: client)
            return
        }
        guard client.handshaked else {
            send(.error("handshake required"), to: client)
            closeWhenFlushed(client)
            return
        }
        if frame.type == HandoffFrame.request.rawValue {
            handleHandoffRequest(frame, from: client)
            return
        }
        let message: DaemonMessage
        do {
            message = try DaemonMessage(frame: frame)
        } catch {
            switch frame.frameType {
            case .spawn: send(.spawned(SpawnedReply(ok: false, error: "invalid spawn JSON")), to: client)
            case .attach: send(.attached(AttachedReply(ok: false, error: "invalid attach JSON")), to: client)
            case .resize: break
            default: send(.error("unknown frame type"), to: client)
            }
            return
        }
        switch message {
        case .spawn(let request): handleSpawn(request, from: client)
        case .attach(let request): handleAttach(request, from: client)
        case .input(let bytes):
            if let session = attachedSession(client) {
                boxReceived(bytes, for: session)
                if windowClient == nil {
                    handleHumanInput(bytes, for: session)
                } else if !TypedInput.isTerminalGeneratedReport(ArraySlice(bytes)) {
                    session.recentInputHoldUntil = now() + 300
                }
                handleSessionInput(bytes, for: session)
                writeInput(bytes, to: session)
            }
        case .resize(let size):
            if let session = attachedSession(client), size.cols > 0, size.rows > 0 { resize(session, to: size) }
        case .kill(let id):
            let session = id.map { sessions[$0] } ?? attachedSession(client)
            if let session { destroy(session) }
            send(.ack(AckReply(ok: true, killed: session == nil ? 0 : 1)), to: client)
        case .killAll:
            let all = Array(sessions.values)
            for s in all { destroy(s) }
            send(.ack(AckReply(ok: true, killed: all.count)), to: client)
        case .list:
            let ordered = sessions.values.sorted { $0.order < $1.order }
            send(.sessionList(SessionList(sessions: ordered.map(info))), to: client)
        case .windowAttach(let request):
            handleWindowAttach(request, from: client)
        case .windowUpdate(let update):
            handleWindowUpdate(update, from: client)
        case .forwardResponse(let response):
            handleForwardResponse(response, from: client)
        default:
            send(.error("unknown frame type"), to: client)
        }
    }

    private func handleHello(_ frame: DaemonFrame, from client: Client) {
        let version = DaemonProtocol.protocolVersion
        func reject(_ reason: String) {
            send(.helloAck(HelloAck(serverVersion: version, ok: false, text: reason)), to: client)
            closeWhenFlushed(client)
        }
        guard case .hello(let theirs)? = try? DaemonMessage(frame: frame) else {
            reject("malformed Hello frame")
            return
        }
        guard (DaemonProtocol.minProtocolVersion...version).contains(theirs) else {
            reject("protocol version mismatch: client v\(theirs), cortlandd v\(version)")
            return
        }
        client.handshaked = true
        send(.helloAck(HelloAck(serverVersion: version, ok: true, text: Self.buildId)), to: client)
    }

    /// From here on, git run in its workspace takes care (`SandboxedGit`).
    static func rememberSandboxedCheckout(_ meta: [String: JSONValue]?) throws {
        guard let sandbox = PaneLaunch.SandboxState(meta: meta ?? [:]), let workspace = sandbox.workspace else { return }
        try SandboxedCheckouts.remember(workspace, rules: sandbox.rules)
    }

    func registerSpawnedSession(id: String, child: PtySpawn.Child, request: SpawnRequest) -> Session {
        let session = Session(id: id, order: nextOrder, child: child, request: request,
                              replayCapacity: request.replayCapacity ?? config.replayBytes)
        nextOrder += 1
        sessions[id] = session
        watch(child.master, EVFILT_READ)
        if change(UInt(child.pid), EVFILT_PROC, EV_ADD | EV_ONESHOT, UInt32(NOTE_EXIT)) != 0 {
            unreaped.insert(child.pid)
        }
        // A lead's pane may be open again.
        queueRunners.keys.forEach(queueLeadsChanged)
        return session
    }

    private func handleSpawn(_ request: SpawnRequest, from client: Client) {
        var id = (request.sessionId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if id.isEmpty || sessions[id] != nil { id = UUID().uuidString.lowercased() }

        do {
            try Self.rememberSandboxedCheckout(request.meta)
        } catch {
            DaemonLog.write("\(error); a sandboxed program wasn't started")
            send(.spawned(SpawnedReply(ok: false, error: "\(error)")), to: client)
            return
        }
        var request = request
        let started: (child: PtySpawn.Child, proxy: PaneProxy?)
        do {
            started = try startProgram(&request)
        } catch {
            DaemonLog.write("\(error) (\(request.program))")
            send(.spawned(SpawnedReply(ok: false, error: error.description)), to: client)
            return
        }
        let child = started.child
        let session = registerSpawnedSession(id: id, child: child, request: request)
        setProxy(started.proxy, of: session)
        detach(client)
        session.client = client
        client.sessionId = id
        send(.spawned(SpawnedReply(ok: true, sessionId: id, pid: Int(child.pid))), to: client)
        pushStateEvent([
            "kind": .string("session_opened"),
            "sessionId": .string(id),
            "paneId": .string(session.paneId),
            "meta": .object(session.meta),
        ])
        reloadOpenTasksFromSessions()
        queueNewLeadOpened(session)
    }

    private func handleAttach(_ request: AttachRequest, from client: Client) {
        let id = request.sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let session = sessions[id] else {
            send(.attached(AttachedReply(ok: false, error: "session not found")), to: client)
            return
        }
        // Milestone 1: one attachment per session. The old connection stays open
        // but gets no more output and its input is ignored.
        forget(id)
        detach(client)
        session.client = client
        client.sessionId = id
        if request.keepHeadless != true { session.meta["headless"] = nil }
        checksSessionAttached(session, keepHeadless: request.keepHeadless == true)
        // The window shows it now, and answers reads of it.
        session.screen = nil

        let replay = request.replay == false ? Data() : session.replay.replay()
        var agentState = session.agentStateSnapshot()
        agentState.turn = riskTurnUnderWay(session)
        send(.attached(AttachedReply(ok: true, sessionId: id, pid: Int(session.pid), exited: session.exit != nil,
                                     exitCode: Int(session.exit?.code ?? 0), replayBytes: replay.count,
                                     cols: session.size.cols, rows: session.size.rows,
                                     agentState: agentState)), to: client)
        for start in stride(from: 0, to: replay.count, by: DaemonProtocol.replayChunkSize) {
            let end = min(start + DaemonProtocol.replayChunkSize, replay.count)
            send(.output(Data(replay[(replay.startIndex + start)..<(replay.startIndex + end)])), to: client)
        }
        send(.replayDone, to: client)

        if let exit = session.exit {
            send(.exited(code: exit.code), to: client)
            // A client lost during the replay leaves the session for the next attach.
            guard !client.closed, !client.gone else { return }
            session.riskLooked = true
            if riskHolds(session) {
                forget(session.id)
                session.client = nil
            } else {
                destroy(session, paneStillOpen: windowClient != nil)
            }
            return
        }
        updateFlow(session)
        let size = TerminalSize(cols: request.cols ?? session.size.cols, rows: request.rows ?? session.size.rows,
                                pixelWidth: request.pixelWidth ?? session.size.pixelWidth,
                                pixelHeight: request.pixelHeight ?? session.size.pixelHeight)
        guard size.cols > 0, size.rows > 0 else { return }
        let changed = size != session.size
        resize(session, to: size)
        // The kernel signals only a changed size; a full-screen program must redraw anyway.
        if !changed {
            let group = tcgetpgrp(session.master)
            kill(group > 0 ? -group : session.pid, SIGWINCH)
        }
    }

    /// No connection's frames go to session `id` any more: not its client's, nor
    /// those still unread from one that is gone.
    private func forget(_ id: String) {
        for client in clients.values where client.sessionId == id { client.sessionId = nil }
    }

    private func attachedSession(_ client: Client) -> Session? {
        client.sessionId.flatMap { sessions[$0] }
    }

    private func info(_ session: Session) -> SessionInfo {
        let group = session.master >= 0 ? tcgetpgrp(session.master) : -1
        let foreground: pid_t? = group > 0 ? group : nil
        func text(_ key: String) -> String? {
            guard case .string(let s)? = session.meta[key], !s.isEmpty else { return nil }
            return s
        }
        let cwd = ProcessQueries.workingDirectory(foreground ?? session.pid) ?? text("cwd") ?? session.spawnCwd
        // A live session's exitCode is -1 here, and 0 in Attached, as on Linux.
        return SessionInfo(
            sessionId: session.id, pid: Int(session.pid), attached: session.client != nil,
            exited: session.exit != nil, exitCode: Int(session.exit?.code ?? -1), replayBytes: session.replay.count,
            busy: session.exit == nil
                && isBusy(session, foreground: group),
            cwd: cwd.isEmpty ? nil : cwd, meta: session.meta.isEmpty ? nil : session.meta,
            agentState: session.agentStateSnapshot(),
            foregroundPid: foreground.map(Int.init), foregroundName: foreground.flatMap(ProcessQueries.name)
        )
    }

    private func isBusy(_ session: Session, foreground: pid_t) -> Bool {
        var isCommand = false
        if case .string(let command)? = session.meta["command"], !command.isEmpty { isCommand = true }
        if case .array(let argv)? = session.meta["argv"], !argv.isEmpty { isCommand = true }
        return ProcessQueries.isBusy(root: session.pid, foreground: foreground, isCommandPane: isCommand)
    }

    // MARK: - PTY I/O

    /// Reads what the PTY has, up to the budget. False when nothing was there.
    private func readOutput(_ session: Session) -> Bool {
        var output = Data()
        while output.count < Self.readBudget {
            let n = Darwin.read(session.master, &readBuffer, readBuffer.count)
            if n > 0 {
                output.append(contentsOf: readBuffer[..<n])
                continue
            }
            if n < 0, errno == EINTR { continue }
            // EOF or EIO: every process closed its side. The exit itself comes from kqueue.
            if n == 0 || errno != EAGAIN { unwatch(session.master, EVFILT_READ) }
            break
        }
        guard !output.isEmpty else { return false }
        session.replay.append(output)
        session.pasteMode.feed(output)
        screenAndWaitersSaw(output, from: session)
        noticePromptBeforeHooks(output, from: session)
        let text = String(decoding: output, as: UTF8.self)
        for event in session.oscParser.consumeEvents(from: text) {
            switch event {
            case .agentStatus(let token):
                applyHookStatusToken(token, to: session, fromOutput: true)
            case .commandMark(let mark) where mark.kind == "D":
                session.gated = false
                session.promptTail = Data()
                session.staleHelper = false
                clearDraft(for: session)
                transitionAgentState(session, to: .idle, hookAuthoritative: false)
            default:
                break
            }
        }
        if let client = session.client {
            send(.output(output), to: client)
            updateFlow(session)
        }
        return true
    }

    /// Stops reading the PTY while the client is far behind; resumes once it has
    /// caught up, or has gone.
    private func updateFlow(_ session: Session) {
        guard session.master >= 0 else { return }
        let waiting = session.client?.outbox.count ?? 0
        if !session.paused, waiting > Self.outboxHighWater {
            session.paused = true
            unwatch(session.master, EVFILT_READ)
        } else if session.paused, waiting <= Self.outboxLowWater {
            session.paused = false
            watch(session.master, EVFILT_READ)
        }
    }

    func writeInput(_ bytes: Data, to session: Session) {
        guard session.master >= 0, !bytes.isEmpty else { return }
        guard session.inputQueue.count + bytes.count <= Self.maxInputQueue else {
            DaemonLog.write("session \(session.id): dropped \(bytes.count) input bytes, its program is not reading")
            return
        }
        let wasEmpty = session.inputQueue.isEmpty
        session.inputQueue.append(bytes)
        if wasEmpty { flushInput(session) }
    }

    private func flushInput(_ session: Session) {
        guard session.master >= 0 else { return }
        // Any error but a full buffer means the child is going away.
        if let error = writeQueue(&session.inputQueue, to: session.master), error != EAGAIN {
            session.inputQueue = ByteQueue()
            unwatch(session.master, EVFILT_WRITE)
        }
    }

    private func resize(_ session: Session, to size: TerminalSize) {
        guard session.master >= 0 else { return }
        session.size = size
        session.screen?.resize(size)
        var ws = PtySpawn.winsize(size)
        _ = ioctl(session.master, TIOCSWINSZ, &ws)
    }

    // MARK: - Session end

    private func childExited(_ pid: pid_t) {
        guard let session = sessions.values.first(where: { $0.pid == pid }) else {
            unreaped.remove(pid)  // killed: `dying` reaps it
            return
        }
        var status: Int32 = 0
        let reaped = waitpid(pid, &status, WNOHANG)
        // NOTE_EXIT can arrive just before the child can be waited for.
        if reaped == 0 {
            unreaped.insert(pid)
            return
        }
        unreaped.remove(pid)
        // Exited normally: the code; by a signal: -1, as on Linux.
        let code: Int32 = reaped == pid && status & 0x7F == 0 ? (status >> 8) & 0xFF : -1

        // Whatever it printed last is still in the PTY. Bounded, in case a
        // background job still has the PTY open and keeps writing.
        var reads = 0
        while reads < 8, readOutput(session) { reads += 1 }
        endActivity(session)
        riskTurnOver(session)
        // Nobody is left to fix anything.
        dropChecks(session, ended: true)
        session.pid = 0
        closeMaster(session)
        closeProxy(session)
        clearDraft(for: session)
        if let sandbox = session.sandbox { sandboxEnded(sandbox, paneID: session.paneId) }

        if session.isCommandPane {
            transitionAgentState(session, to: .done, hookAuthoritative: session.hookAuthoritative, emitWorkerEvent: false)
        } else {
            transitionAgentState(session, to: .idle, hookAuthoritative: false, emitWorkerEvent: false)
        }
        onWorkerSessionExited(session, exitCode: Int(code))
        queueNewLeadGone(session.paneId)
        resolveOutputWaitersOnClose(sessionId: session.id)
        let kept = riskKeepsEnded(session)
        pushExited(session, code: code)

        if let client = session.client {
            send(.exited(code: code), to: client)
        }
        // Still attached after that send, so the client has been told.
        if (session.client != nil && !kept) || config.exitedTTL == 0 {
            // When a window is attached, the pane remains on screen until the
            // window explicitly sends `pane_closed`; don't emit "closed" yet.
            let paneStillOpen = (session.client != nil && windowClient != nil)
            destroy(session, paneStillOpen: paneStillOpen)
            return
        }
        if session.client != nil {  // the agent view showed it end
            session.riskLooked = true
            forget(session.id)
            session.client = nil
        }
        session.exit = (code, now())
        queueLeadChanged(session)
        // Kept up to a day for a window to show how it ended: its last
        // output, not the whole replay (up to 4 MB, for each of 64).
        session.replay.keepLast(Self.exitedReplayBytes)
    }

    /// `kept`: the window goes on listing it (`riskKeep`).
    func pushExited(_ session: Session, code: Int32) {
        var event: [String: JSONValue] = [
            "kind": .string("session_exited"),
            "sessionId": .string(session.id),
            "paneId": .string(session.paneId),
            "exitCode": .number(Double(code)),
        ]
        if session.riskKeep != nil { event["kept"] = .bool(true) }
        pushStateEvent(event)
    }

    private func pruneExited() {
        let exited = sessions.values.filter { $0.exit != nil }.sorted { $0.exit!.at < $1.exit!.at }
        let overflow = exited.count - Self.maxRetainedExited
        for (index, session) in exited.enumerated()
        where index < overflow || now() - session.exit!.at >= config.exitedTTL {
            destroy(session)
        }
    }

    /// Forgets the session, hanging up its child if it is still running.
    func destroy(_ session: Session, paneStillOpen: Bool = false) {
        let wasPresent = sessions.removeValue(forKey: session.id) != nil
        if let sandbox = session.sandbox {
            closedSandboxes[session.paneId] = sandbox
            // Claude Code saves its state as it's hung up: `reapDying` has this once it's gone.
            if session.pid > 0 { dyingSandboxes[session.pid] = (sandbox, session.paneId) }
        }
        forget(session.id)
        session.client = nil
        if session.pid > 0 {
            let group = tcgetpgrp(session.master)
            // With a shell at its prompt, none: the rest of its group is in the background.
            let foreground = group > 0 && isBusy(session, foreground: group) ? group : 0
            for group in Set([session.pid, foreground]) where group > 0 {
                kill(-group, SIGHUP)
                kill(-group, SIGCONT)  // a stopped program acts on no signal
            }
            // Closing the terminal hangs the shell up again, which can end bash
            // before it has hung up its background jobs: reapDying closes it.
            if session.master >= 0 {
                unwatch(session.master, EVFILT_READ)
                unwatch(session.master, EVFILT_WRITE)
            }
            dying.append((session.pid, false, foreground, now() + Self.killGraceMs, false,
                          session.master, now() + Self.hangupGraceMs))
            session.master = -1
            session.inputQueue = ByteQueue()
        }
        closeMaster(session)
        closeProxy(session)
        if wasPresent {
            endActivity(session)
            dropChecks(session, ended: true)
            risk.forget(session.id)
            checksShown[session.paneId] = nil
            checksProgress[session.paneId] = nil
            resolveStatusWaiters(sessionId: session.id, newState: nil, closed: true)
            resolveOutputWaitersOnClose(sessionId: session.id)
            queueNewLeadGone(session.paneId)
            queueLeadChanged(session)
            if !paneStillOpen {
                onWorkerSessionClosed(paneId: session.paneId)
            }
            lastAgentEventByPane.removeValue(forKey: session.paneId)
            pushStateEvent([
                "kind": .string("session_closed"),
                "sessionId": .string(session.id),
                "paneId": .string(session.paneId),
            ])
        }
    }

    func closeMaster(_ session: Session) {
        guard session.master >= 0 else { return }
        close(session.master)
        session.master = -1
        session.inputQueue = ByteQueue()
    }

    func closeProxy(_ session: Session) {
        session.proxy?.close()
        session.proxy = nil
    }

    func reapDying() {
        for index in dying.indices.reversed() {
            var child = dying[index]
            var status: Int32 = 0
            if !child.reaped {
                let reaped = waitpid(child.pid, &status, WNOHANG)
                // One a takeover adopted is not this daemon's child: it is gone
                // once nothing answers to its pid.
                child.reaped = reaped > 0 || (reaped < 0 && (errno != ECHILD || kill(child.pid, 0) != 0))
            }
            if child.master >= 0, child.reaped || now() >= child.closeAt {
                close(child.master)
                child.master = -1
            }
            // The child's pid is its session's id. Once gone, the group's id can be reused.
            if child.foreground > 0, !ProcessQueries.isAlive(group: child.foreground, session: child.pid) {
                child.foreground = 0
            }
            if !child.killed, now() >= child.killAt {
                if child.foreground > 0 { kill(-child.foreground, SIGKILL) }
                if !child.reaped { kill(-child.pid, SIGKILL) }
                child.foreground = 0
                child.killed = true
            }
            if child.reaped, child.foreground == 0 {
                dying.remove(at: index)
                if let ended = dyingSandboxes.removeValue(forKey: child.pid) { sandboxEnded(ended.sandbox, paneID: ended.paneID) }
            } else {
                dying[index] = child
            }
        }
    }

    // MARK: - Descriptors

    /// Writes as much of `queue` as the descriptor takes, watching for writability
    /// while any is left. Returns nil when all of it went, else the errno.
    func writeQueue(_ queue: inout ByteQueue, to fd: Int32) -> Int32? {
        var written = 0
        var failure: Int32?
        queue.withUnsafeBytes { bytes in
            while written < bytes.count {
                let n = Darwin.write(fd, bytes.baseAddress! + written, bytes.count - written)
                if n > 0 {
                    written += n
                } else if n < 0, errno == EINTR {
                    continue
                } else {
                    failure = n == 0 ? EAGAIN : errno
                    break
                }
            }
        }
        queue.consume(written)
        if failure == nil {
            unwatch(fd, EVFILT_WRITE)
        } else if failure == EAGAIN {
            watch(fd, EVFILT_WRITE)
        }
        return failure
    }

    func setNonBlockingCloseOnExec(_ fd: Int32) {
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
    }

    func watch(_ fd: Int32, _ filter: Int32) {
        _ = change(UInt(fd), filter, EV_ADD)
    }

    func watchProcessExit(_ pid: pid_t) -> Bool {
        change(UInt(pid), EVFILT_PROC, EV_ADD | EV_ONESHOT, UInt32(NOTE_EXIT)) == 0
    }

    func unwatch(_ fd: Int32, _ filter: Int32) {
        _ = change(UInt(fd), filter, EV_DELETE)
    }

    func change(_ ident: UInt, _ filter: Int32, _ flags: Int32, _ fflags: UInt32 = 0) -> Int32 {
        var event = kevent(ident: ident, filter: Int16(filter), flags: UInt16(flags), fflags: fflags, data: 0, udata: nil)
        return kevent(kq, &event, 1, nil, 0, nil)
    }

    // MARK: - Helpers

    /// Milliseconds on a clock that keeps counting while the Mac sleeps.
    func now() -> Int {
        Int(clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1_000_000)
    }

    /// The app's version when running from its bundle (Bundle.main is then the .app).
    static let buildId = DaemonBuild.id()
}

func describe(_ error: Int32) -> String {
    String(cString: strerror(error))
}
