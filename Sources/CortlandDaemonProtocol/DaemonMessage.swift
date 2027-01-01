import Foundation

// Typed Milestone 1 messages (cortland-linux docs/cortlandd.md, "Protocol
// Version Handshake" and "Session & I/O Frames"; binary layouts from
// daemonprotocol.h). JSON payloads are written the way Qt's
// QJsonDocument::Compact writes a QJsonObject: no whitespace, keys in sorted
// order, `/` unescaped. Decoding ignores JSON fields it does not know, so later
// additive fields (agentState, windowToken, displaced, attachedCount, ...) are
// tolerated.

public enum DaemonMessage: Equatable, Sendable {
    case hello(version: UInt32)
    case helloAck(HelloAck)
    case spawn(SpawnRequest)
    case spawned(SpawnedReply)
    case attach(AttachRequest)
    case attached(AttachedReply)
    /// Raw PTY input bytes.
    case input(Data)
    /// Raw PTY output bytes (live output and replay chunks alike).
    case output(Data)
    case resize(TerminalSize)
    /// nil kills the session attached on this connection (an empty payload).
    case kill(sessionId: String?)
    case exited(code: Int32)
    case replayDone
    case killAll
    case ack(AckReply)
    case list
    case sessionList(SessionList)
    case windowAttach(WindowAttachRequest)
    case windowAttachAck(WindowAttachAck)
    case stateEvent([String: JSONValue])
    case windowUpdate([String: JSONValue])
    case forwardRequest(ForwardRequestMessage)
    case forwardResponse(ForwardResponseMessage)
    case error(String)
    /// A frame type this module does not model (handoff, Milestone 3+, or unassigned).
    case unknown(type: UInt8, payload: Data)

    public var frame: DaemonFrame {
        get throws {
            switch self {
            case .hello(let version):
                var p = Data()
                appendUInt32BE(version, to: &p)
                return DaemonFrame(.hello, payload: p)
            case .helloAck(let ack):
                var p = Data()
                appendUInt32BE(ack.serverVersion, to: &p)
                p.append(ack.ok ? 1 : 0)
                p.append(Data(ack.text.utf8))
                return DaemonFrame(.helloAck, payload: p)
            case .spawn(let v): return DaemonFrame(.spawn, payload: try encodeJSON(v))
            case .spawned(let v): return DaemonFrame(.spawned, payload: try encodeJSON(v))
            case .attach(let v): return DaemonFrame(.attach, payload: try encodeJSON(v))
            case .attached(let v): return DaemonFrame(.attached, payload: try encodeJSON(v))
            case .input(let bytes): return DaemonFrame(.input, payload: bytes)
            case .output(let bytes): return DaemonFrame(.output, payload: bytes)
            case .resize(let size):
                var p = Data()
                appendUInt16BE(clampUInt16(size.cols), to: &p)
                appendUInt16BE(clampUInt16(size.rows), to: &p)
                appendUInt16BE(clampUInt16(size.pixelWidth), to: &p)
                appendUInt16BE(clampUInt16(size.pixelHeight), to: &p)
                return DaemonFrame(.resize, payload: p)
            case .kill(let sessionId):
                return DaemonFrame(.kill, payload: Data((sessionId ?? "").utf8))
            case .exited(let code):
                var p = Data()
                appendUInt32BE(UInt32(bitPattern: code), to: &p)
                return DaemonFrame(.exited, payload: p)
            case .replayDone: return DaemonFrame(.replayDone)
            case .killAll: return DaemonFrame(.killAll)
            case .ack(let v): return DaemonFrame(.ack, payload: try encodeJSON(v))
            case .list: return DaemonFrame(.list)
            case .sessionList(let v): return DaemonFrame(.sessionList, payload: try encodeJSON(v))
            case .windowAttach(let v): return DaemonFrame(.windowAttach, payload: try encodeJSON(v))
            case .windowAttachAck(let v): return DaemonFrame(.windowAttachAck, payload: try encodeJSON(v))
            case .stateEvent(let v): return DaemonFrame(.stateEvent, payload: try encodeJSON(v))
            case .windowUpdate(let v): return DaemonFrame(.windowUpdate, payload: try encodeJSON(v))
            case .forwardRequest(let v): return DaemonFrame(.forwardRequest, payload: try encodeJSON(v))
            case .forwardResponse(let v): return DaemonFrame(.forwardResponse, payload: try encodeJSON(v))
            case .error(let message): return DaemonFrame(.error, payload: Data(message.utf8))
            case .unknown(let type, let payload): return DaemonFrame(type: type, payload: payload)
            }
        }
    }

    /// The full wire bytes for this message.
    public func encoded() throws -> Data {
        try frame.encoded()
    }

    public init(frame: DaemonFrame) throws {
        guard let type = frame.frameType else {
            self = .unknown(type: frame.type, payload: frame.payload)
            return
        }
        let p = frame.payload
        switch type {
        case .hello:
            // decodeHello: exactly 4 bytes.
            guard p.count == 4 else { throw DaemonProtocolError.malformedPayload(type, "expected 4 bytes, got \(p.count)") }
            self = .hello(version: readUInt32BE(p, at: p.startIndex))
        case .helloAck:
            // decodeHelloAck: at least 5 bytes; any non-zero ok byte is true.
            guard p.count >= 5 else { throw DaemonProtocolError.malformedPayload(type, "expected at least 5 bytes, got \(p.count)") }
            let s = p.startIndex
            self = .helloAck(HelloAck(
                serverVersion: readUInt32BE(p, at: s),
                ok: p[s + 4] != 0,
                text: String(decoding: p[(s + 5)...], as: UTF8.self)
            ))
        case .spawn: self = .spawn(try decodeJSON(type, p))
        case .spawned: self = .spawned(try decodeJSON(type, p))
        case .attach: self = .attach(try decodeJSON(type, p))
        case .attached: self = .attached(try decodeJSON(type, p))
        case .input: self = .input(p)
        case .output: self = .output(p)
        case .resize:
            // decodeResize: exactly 8 bytes.
            guard p.count == 8 else { throw DaemonProtocolError.malformedPayload(type, "expected 8 bytes, got \(p.count)") }
            let s = p.startIndex
            self = .resize(TerminalSize(
                cols: Int(readUInt16BE(p, at: s)),
                rows: Int(readUInt16BE(p, at: s + 2)),
                pixelWidth: Int(readUInt16BE(p, at: s + 4)),
                pixelHeight: Int(readUInt16BE(p, at: s + 6))
            ))
        case .kill:
            // handleKill: empty payload means the attached session; otherwise a trimmed UTF-8 id.
            let id = String(decoding: p, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            self = .kill(sessionId: p.isEmpty ? nil : id)
        case .exited:
            // decodeExited: exactly 4 bytes, int32 BE.
            guard p.count == 4 else { throw DaemonProtocolError.malformedPayload(type, "expected 4 bytes, got \(p.count)") }
            self = .exited(code: Int32(bitPattern: readUInt32BE(p, at: p.startIndex)))
        case .replayDone: self = .replayDone
        case .killAll: self = .killAll
        case .ack: self = .ack(try decodeJSON(type, p))
        case .list: self = .list
        case .sessionList: self = .sessionList(try decodeJSON(type, p))
        case .windowAttach: self = .windowAttach(try decodeJSON(type, p))
        case .windowAttachAck: self = .windowAttachAck(try decodeJSON(type, p))
        case .stateEvent: self = .stateEvent(try decodeJSON(type, p))
        case .windowUpdate: self = .windowUpdate(try decodeJSON(type, p))
        case .forwardRequest: self = .forwardRequest(try decodeJSON(type, p))
        case .forwardResponse: self = .forwardResponse(try decodeJSON(type, p))
        case .error: self = .error(String(decoding: p, as: UTF8.self))
        }
    }
}

// MARK: - Payload types

/// HelloAck: uint32 BE server version, uint8 ok, then UTF-8 text that is the
/// server's buildId when ok, or the error message when not.
public struct HelloAck: Equatable, Sendable {
    public var serverVersion: UInt32
    public var ok: Bool
    public var text: String

    public init(serverVersion: UInt32, ok: Bool, text: String = "") {
        self.serverVersion = serverVersion
        self.ok = ok
        self.text = text
    }

    public var buildId: String? { ok ? text : nil }
    public var error: String? { ok ? nil : text }
}

/// Resize payload: 4 x uint16 BE. Values are clamped to 0...65535 on encode, as
/// encodeResize does.
public struct TerminalSize: Equatable, Sendable {
    public var cols: Int
    public var rows: Int
    public var pixelWidth: Int
    public var pixelHeight: Int

    public init(cols: Int, rows: Int, pixelWidth: Int = 0, pixelHeight: Int = 0) {
        self.cols = cols
        self.rows = rows
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }
}

/// Spawn (0x03): `{sessionId?, program, args, cwd, env, replaceEnv?, cols, rows,
/// pixelWidth, pixelHeight, scopedToSelf, replayCapacity?, meta?, argv0?}`. `env`
/// is a list of `KEY=VALUE` strings. `argv0` is an additive Mac field: the name
/// the program is run under when that isn't `program` ("-zsh", a login shell).
///
/// A remote window's has `serverPrepare`, `argv?`, `sandbox?`,
/// `sandboxAllowNetwork?`, `sandboxConfine?` and `windowToken?`, and none of `program`, `args`,
/// `env` and `scopedToSelf`: the host works those out. No `cwd` there is the
/// host's home folder.
public struct SpawnRequest: Codable, Equatable, Sendable {
    public var sessionId: String?
    public var program: String
    public var args: [String]
    public var cwd: String
    public var env: [String]
    public var replaceEnv: Bool?
    public var cols: Int
    public var rows: Int
    public var pixelWidth: Int
    public var pixelHeight: Int
    public var scopedToSelf: Bool
    public var replayCapacity: Int?
    public var meta: [String: JSONValue]?
    public var argv0: String?
    public var serverPrepare: Bool?
    public var argv: [String]?
    public var sandbox: Bool?
    public var sandboxAllowNetwork: Bool?
    /// The sandbox it never exceeds: `{root, hostsAtMost?}`.
    public var sandboxConfine: [String: JSONValue]?
    public var windowToken: String?

    private enum CodingKeys: String, CodingKey {
        case sessionId, program, args, cwd, env, replaceEnv, cols, rows, pixelWidth, pixelHeight, scopedToSelf
        case replayCapacity, meta, argv0, serverPrepare, argv, sandbox, sandboxAllowNetwork, sandboxConfine, windowToken
    }

    public init(sessionId: String? = nil, program: String, args: [String] = [], cwd: String, env: [String] = [],
                replaceEnv: Bool? = nil, cols: Int, rows: Int, pixelWidth: Int = 0, pixelHeight: Int = 0,
                scopedToSelf: Bool = false, replayCapacity: Int? = nil, meta: [String: JSONValue]? = nil,
                argv0: String? = nil) {
        self.sessionId = sessionId
        self.program = program
        self.args = args
        self.cwd = cwd
        self.env = env
        self.replaceEnv = replaceEnv
        self.cols = cols
        self.rows = rows
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.scopedToSelf = scopedToSelf
        self.replayCapacity = replayCapacity
        self.meta = meta
        self.argv0 = argv0
    }

    /// A pane the host prepares: its shell, or `argv`.
    public init(preparedByHost argv: [String]?, cwd: String?, cols: Int, rows: Int, pixelWidth: Int = 0, pixelHeight: Int = 0,
                sandbox: Bool?, sandboxAllowNetwork: Bool?, sandboxConfine: [String: JSONValue]? = nil, meta: [String: JSONValue], windowToken: String?) {
        self.init(program: "", cwd: cwd ?? "", cols: cols, rows: rows, pixelWidth: pixelWidth, pixelHeight: pixelHeight, meta: meta)
        serverPrepare = true
        self.argv = argv
        self.sandbox = sandbox
        self.sandboxAllowNetwork = sandboxAllowNetwork
        self.sandboxConfine = sandboxConfine
        self.windowToken = windowToken
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(sessionId, forKey: .sessionId)
        if serverPrepare == true {
            if !cwd.isEmpty { try c.encode(cwd, forKey: .cwd) }
        } else {
            try c.encode(program, forKey: .program)
            try c.encode(args, forKey: .args)
            try c.encode(cwd, forKey: .cwd)
            try c.encode(env, forKey: .env)
            try c.encode(scopedToSelf, forKey: .scopedToSelf)
        }
        try c.encodeIfPresent(replaceEnv, forKey: .replaceEnv)
        try c.encode(cols, forKey: .cols)
        try c.encode(rows, forKey: .rows)
        try c.encode(pixelWidth, forKey: .pixelWidth)
        try c.encode(pixelHeight, forKey: .pixelHeight)
        try c.encodeIfPresent(replayCapacity, forKey: .replayCapacity)
        try c.encodeIfPresent(meta, forKey: .meta)
        try c.encodeIfPresent(argv0, forKey: .argv0)
        try c.encodeIfPresent(serverPrepare, forKey: .serverPrepare)
        try c.encodeIfPresent(argv, forKey: .argv)
        try c.encodeIfPresent(sandbox, forKey: .sandbox)
        try c.encodeIfPresent(sandboxAllowNetwork, forKey: .sandboxAllowNetwork)
        try c.encodeIfPresent(sandboxConfine, forKey: .sandboxConfine)
        try c.encodeIfPresent(windowToken, forKey: .windowToken)
    }

    /// Missing fields take daemonserver.cpp handleSpawn's defaults: empty
    /// program/args/cwd/env, cols 80 and rows 24 (at least 1), pixel sizes 0 (at
    /// least 0), scopedToSelf false.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessionId = try c.decodeIfPresent(String.self, forKey: .sessionId)
        program = try c.decodeIfPresent(String.self, forKey: .program) ?? ""
        args = try c.decodeIfPresent([String].self, forKey: .args) ?? []
        cwd = try c.decodeIfPresent(String.self, forKey: .cwd) ?? ""
        env = try c.decodeIfPresent([String].self, forKey: .env) ?? []
        replaceEnv = try c.decodeIfPresent(Bool.self, forKey: .replaceEnv)
        cols = max(1, try c.decodeIfPresent(Int.self, forKey: .cols) ?? 80)
        rows = max(1, try c.decodeIfPresent(Int.self, forKey: .rows) ?? 24)
        pixelWidth = max(0, try c.decodeIfPresent(Int.self, forKey: .pixelWidth) ?? 0)
        pixelHeight = max(0, try c.decodeIfPresent(Int.self, forKey: .pixelHeight) ?? 0)
        scopedToSelf = try c.decodeIfPresent(Bool.self, forKey: .scopedToSelf) ?? false
        replayCapacity = try c.decodeIfPresent(Int.self, forKey: .replayCapacity)
        meta = try c.decodeIfPresent([String: JSONValue].self, forKey: .meta)
        argv0 = try c.decodeIfPresent(String.self, forKey: .argv0)
        serverPrepare = try c.decodeIfPresent(Bool.self, forKey: .serverPrepare)
        argv = try c.decodeIfPresent([String].self, forKey: .argv)
        sandbox = try c.decodeIfPresent(Bool.self, forKey: .sandbox)
        sandboxAllowNetwork = try c.decodeIfPresent(Bool.self, forKey: .sandboxAllowNetwork)
        sandboxConfine = try c.decodeIfPresent([String: JSONValue].self, forKey: .sandboxConfine)
        windowToken = try c.decodeIfPresent(String.self, forKey: .windowToken)
    }
}

/// Spawned (0x04): `{ok, sessionId?, pid?, error?, cwd?, sandbox?, displaced?}`.
/// Linux says `cwd`, where the program started, `sandbox` for a sandboxed one,
/// and `displaced` when it refuses because another window took over.
public struct SpawnedReply: Codable, Equatable, Sendable {
    public var ok: Bool
    public var sessionId: String?
    public var pid: Int?
    public var error: String?
    public var cwd: String?
    public var sandbox: Bool?
    public var displaced: Bool?

    public init(ok: Bool, sessionId: String? = nil, pid: Int? = nil, error: String? = nil, cwd: String? = nil,
                sandbox: Bool? = nil) {
        self.cwd = cwd
        self.sandbox = sandbox
        self.ok = ok
        self.sessionId = sessionId
        self.pid = pid
        self.error = error
    }
}

/// Attach (0x05): `{sessionId, cols, rows, pixelWidth, pixelHeight, replay?,
/// keepHeadless?, windowToken?}`. `replay` defaults to true on the daemon. A missing size
/// field means the session's last size (daemonserver.cpp handleAttach), so the
/// sizes are optional; a missing sessionId decodes as "" (session not found).
public struct AttachRequest: Codable, Equatable, Sendable {
    public var sessionId: String
    public var cols: Int?
    public var rows: Int?
    public var pixelWidth: Int?
    public var pixelHeight: Int?
    public var replay: Bool?
    public var keepHeadless: Bool?
    public var windowToken: String?

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessionId = try c.decodeIfPresent(String.self, forKey: .sessionId) ?? ""
        cols = try c.decodeIfPresent(Int.self, forKey: .cols)
        rows = try c.decodeIfPresent(Int.self, forKey: .rows)
        pixelWidth = try c.decodeIfPresent(Int.self, forKey: .pixelWidth)
        pixelHeight = try c.decodeIfPresent(Int.self, forKey: .pixelHeight)
        replay = try c.decodeIfPresent(Bool.self, forKey: .replay)
        keepHeadless = try c.decodeIfPresent(Bool.self, forKey: .keepHeadless)
        windowToken = try c.decodeIfPresent(String.self, forKey: .windowToken)
    }

    public init(sessionId: String, cols: Int?, rows: Int?, pixelWidth: Int? = 0, pixelHeight: Int? = 0,
                replay: Bool? = nil, keepHeadless: Bool? = nil, windowToken: String? = nil) {
        self.windowToken = windowToken
        self.sessionId = sessionId
        self.cols = cols
        self.rows = rows
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.replay = replay
        self.keepHeadless = keepHeadless
    }
}

/// Attached (0x06): `{ok, sessionId?, pid?, exited?, exitCode?, replayBytes?, cols?,
/// rows?, agentState?, error?, displaced?}`. `displaced`: refused, as another
/// window took over from the one whose token this has. `replayBytes` counts exactly the replay bytes (Output frames)
/// before ReplayDone. `cols` and `rows` are additive Mac fields: the size the
/// session had before this Attach, which its replay was written for.
public struct AttachedReply: Codable, Equatable, Sendable {
    public var ok: Bool
    public var sessionId: String?
    public var pid: Int?
    public var exited: Bool?
    public var exitCode: Int?
    public var replayBytes: Int?
    public var cols: Int?
    public var rows: Int?
    public var agentState: AgentStateSnapshot?
    public var error: String?
    public var displaced: Bool?

    public init(ok: Bool, sessionId: String? = nil, pid: Int? = nil, exited: Bool? = nil, exitCode: Int? = nil,
                replayBytes: Int? = nil, cols: Int? = nil, rows: Int? = nil,
                agentState: AgentStateSnapshot? = nil, error: String? = nil) {
        self.ok = ok
        self.sessionId = sessionId
        self.pid = pid
        self.exited = exited
        self.exitCode = exitCode
        self.replayBytes = replayBytes
        self.cols = cols
        self.rows = rows
        self.agentState = agentState
        self.error = error
    }
}

/// Ack (0x0E), the reply to Kill and KillAll: `{ok, killed?, error?}`.
public struct AckReply: Codable, Equatable, Sendable {
    public var ok: Bool
    public var killed: Int?
    public var error: String?

    public init(ok: Bool, killed: Int? = nil, error: String? = nil) {
        self.ok = ok
        self.killed = killed
        self.error = error
    }
}

/// SessionList (0x10), the reply to List: `{sessions: [...], tabLayouts?}`.
/// Linux keeps `tabLayouts` for remote windows, oldest first: `{tabId, tree,
/// sessions: {paneId: sessionId}, activePane?, title?}`.
public struct SessionList: Codable, Equatable, Sendable {
    public var sessions: [SessionInfo]
    public var tabLayouts: [JSONValue]?

    public init(sessions: [SessionInfo], tabLayouts: [JSONValue]? = nil) {
        self.sessions = sessions
        self.tabLayouts = tabLayouts
    }
}

/// `{sessionId, pid, attached, exited, exitCode, replayBytes, busy?, cwd?, meta?,
/// agentState?, foregroundPid?, foregroundName?}`. The two foreground fields are additive Mac
/// fields that Linux ignores: the PTY's foreground process group and its leader's
/// program name, absent once the session has exited.
public struct SessionInfo: Codable, Equatable, Sendable {
    public var sessionId: String
    public var pid: Int
    public var attached: Bool
    public var exited: Bool
    public var exitCode: Int
    public var replayBytes: Int
    public var busy: Bool?
    public var cwd: String?
    public var meta: [String: JSONValue]?
    public var agentState: AgentStateSnapshot?
    public var foregroundPid: Int?
    public var foregroundName: String?

    public init(sessionId: String, pid: Int, attached: Bool, exited: Bool, exitCode: Int, replayBytes: Int,
                busy: Bool? = nil, cwd: String? = nil, meta: [String: JSONValue]? = nil,
                agentState: AgentStateSnapshot? = nil,
                foregroundPid: Int? = nil, foregroundName: String? = nil) {
        self.sessionId = sessionId
        self.pid = pid
        self.attached = attached
        self.exited = exited
        self.exitCode = exitCode
        self.replayBytes = replayBytes
        self.busy = busy
        self.cwd = cwd
        self.meta = meta
        self.agentState = agentState
        self.foregroundPid = foregroundPid
        self.foregroundName = foregroundName
    }
}

/// Optional per-session agent state snapshot carried on `Attached` (0x06),
/// `SessionList` (0x10), `WindowAttachAck` (0x21), and `StateEvent` (0x22).
public struct AgentStateSnapshot: Codable, Equatable, Sendable {
    public var state: String
    public var changedAtMs: Int64
    public var hookAuthoritative: Bool
    public var staleHelper: Bool?
    public var name: String?
    public var tabId: String?
    public var tabTitle: String?
    public var telemetry: [String: JSONValue]?
    public var logPath: String?
    public var agent: String?
    public var hasUnsentInput: Bool?
    /// Its screen is watched for a question (the `gated` status).
    public var gated: Bool?
    /// `Attached` only: a pane's turn under way, `{state, startedAtMs, baseline?}`,
    /// for the window to scan as it ends (the risky change alarm).
    public var turn: [String: JSONValue]?

    public init(state: String, changedAtMs: Int64, hookAuthoritative: Bool,
                staleHelper: Bool? = nil, name: String? = nil, tabId: String? = nil,
                tabTitle: String? = nil, telemetry: [String: JSONValue]? = nil,
                logPath: String? = nil, agent: String? = nil,
                hasUnsentInput: Bool? = nil, gated: Bool? = nil, turn: [String: JSONValue]? = nil) {
        self.state = state
        self.changedAtMs = changedAtMs
        self.hookAuthoritative = hookAuthoritative
        self.staleHelper = staleHelper
        self.name = name
        self.tabId = tabId
        self.tabTitle = tabTitle
        self.telemetry = telemetry
        self.logPath = logPath
        self.agent = agent
        self.hasUnsentInput = hasUnsentInput
        self.gated = gated
        self.turn = turn
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        state = try c.decodeIfPresent(String.self, forKey: .state) ?? "idle"
        changedAtMs = try c.decodeIfPresent(Int64.self, forKey: .changedAtMs) ?? 0
        hookAuthoritative = try c.decodeIfPresent(Bool.self, forKey: .hookAuthoritative) ?? false
        staleHelper = try c.decodeIfPresent(Bool.self, forKey: .staleHelper)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        tabId = try c.decodeIfPresent(String.self, forKey: .tabId)
        tabTitle = try c.decodeIfPresent(String.self, forKey: .tabTitle)
        telemetry = try c.decodeIfPresent([String: JSONValue].self, forKey: .telemetry)
        logPath = try c.decodeIfPresent(String.self, forKey: .logPath)
        agent = try c.decodeIfPresent(String.self, forKey: .agent)
        hasUnsentInput = try c.decodeIfPresent(Bool.self, forKey: .hasUnsentInput)
        gated = try c.decodeIfPresent(Bool.self, forKey: .gated)
        turn = try c.decodeIfPresent([String: JSONValue].self, forKey: .turn)
    }
}

/// WindowAttach (0x20): `{controlSocketPath?, configPath?, sessionAutoApprove?,
/// windowEnv?, termProgramVersion?, approvalModeFilePath?, shimDirectoryPath?,
/// initialTasks?, initialParentOf?, headlessChecks?}`. `headlessChecks`: the
/// window leaves headless sessions' checks to cortlandd, even one it shows in
/// the agent view. A remote window's also has `remote`, `approvalMode`,
/// `sandboxApprovalMode`, `queueChecks`, `windowToken?` (the one it had, on
/// attaching again), `windowLabel` (what other windows call it) and `takeover?`
/// (displace the window that's attached) or `multiAttach?` (attach beside it),
/// and nothing else of this Mac's.
public struct WindowAttachRequest: Codable, Equatable, Sendable {
    public var controlSocketPath: String?
    public var configPath: String?
    public var sessionAutoApprove: Bool?
    public var windowEnv: [String]?
    public var termProgramVersion: String?
    public var approvalModeFilePath: String?
    public var shimDirectoryPath: String?
    public var initialTasks: [JSONValue]?
    public var initialParentOf: [String: String]?
    public var headlessChecks: Bool?
    public var remote: Bool?
    public var approvalMode: String?
    public var sandboxApprovalMode: String?
    public var queueChecks: Bool?
    public var windowToken: String?
    public var windowLabel: String?
    public var takeover: Bool?
    public var multiAttach: Bool?

    public init(
        controlSocketPath: String? = nil,
        configPath: String? = nil,
        sessionAutoApprove: Bool? = nil,
        windowEnv: [String]? = nil,
        termProgramVersion: String? = nil,
        approvalModeFilePath: String? = nil,
        shimDirectoryPath: String? = nil,
        initialTasks: [JSONValue]? = nil,
        initialParentOf: [String: String]? = nil,
        headlessChecks: Bool? = nil
    ) {
        self.controlSocketPath = controlSocketPath
        self.configPath = configPath
        self.sessionAutoApprove = sessionAutoApprove
        self.windowEnv = windowEnv
        self.termProgramVersion = termProgramVersion
        self.approvalModeFilePath = approvalModeFilePath
        self.shimDirectoryPath = shimDirectoryPath
        self.initialTasks = initialTasks
        self.initialParentOf = initialParentOf
        self.headlessChecks = headlessChecks
    }
}

/// WindowAttachAck (0x21): `{ok, ownsControlSocket, ownsTasks?, controlSocketPath?, snapshot?, error?,
/// capabilities?, windowToken?, windowId?, already_attached?, supportsTakeover?, supportsMultiAttach?, attachedWindow?,
/// displacedPrevious?, previousWindow?}`. `capabilities` has `headless_checks` when cortlandd runs
/// headless sessions' checks.
public struct WindowAttachAck: Codable, Equatable, Sendable {
    public var ok: Bool
    public var ownsControlSocket: Bool
    public var ownsTasks: Bool?
    public var controlSocketPath: String?
    public var snapshot: [String: JSONValue]?
    public var error: String?
    public var capabilities: [String]?
    /// What a remote window's Spawns and Attaches carry.
    public var windowToken: String?
    public var windowId: String?
    /// Refused: another window is attached.
    public var alreadyAttached: Bool?
    /// Refused, and `takeover` would displace `attachedWindow`.
    public var supportsTakeover: Bool?
    /// Refused, and `multiAttach` would attach beside `attachedWindow`.
    public var supportsMultiAttach: Bool?
    public var attachedWindow: AttachedWindow?
    /// Took over, from `previousWindow`.
    public var displacedPrevious: Bool?
    public var previousWindow: AttachedWindow?

    enum CodingKeys: String, CodingKey {
        case ok, ownsControlSocket, ownsTasks, controlSocketPath, snapshot, error, capabilities, windowToken, windowId
        case supportsTakeover, supportsMultiAttach, attachedWindow, displacedPrevious, previousWindow
        case alreadyAttached = "already_attached"
    }

    public init(
        ok: Bool,
        ownsControlSocket: Bool,
        ownsTasks: Bool? = nil,
        controlSocketPath: String? = nil,
        snapshot: [String: JSONValue]? = nil,
        error: String? = nil,
        capabilities: [String]? = nil
    ) {
        self.ok = ok
        self.ownsControlSocket = ownsControlSocket
        self.ownsTasks = ownsTasks
        self.controlSocketPath = controlSocketPath
        self.snapshot = snapshot
        self.error = error
        self.capabilities = capabilities
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        ownsControlSocket = try c.decodeIfPresent(Bool.self, forKey: .ownsControlSocket) ?? false
        ownsTasks = try c.decodeIfPresent(Bool.self, forKey: .ownsTasks)
        controlSocketPath = try c.decodeIfPresent(String.self, forKey: .controlSocketPath)
        snapshot = try c.decodeIfPresent([String: JSONValue].self, forKey: .snapshot)
        error = try c.decodeIfPresent(String.self, forKey: .error)
        capabilities = try c.decodeIfPresent([String].self, forKey: .capabilities)
        windowToken = try c.decodeIfPresent(String.self, forKey: .windowToken)
        windowId = try c.decodeIfPresent(String.self, forKey: .windowId)
        alreadyAttached = try c.decodeIfPresent(Bool.self, forKey: .alreadyAttached)
        supportsTakeover = try c.decodeIfPresent(Bool.self, forKey: .supportsTakeover)
        supportsMultiAttach = try c.decodeIfPresent(Bool.self, forKey: .supportsMultiAttach)
        attachedWindow = try c.decodeIfPresent(AttachedWindow.self, forKey: .attachedWindow)
        displacedPrevious = try c.decodeIfPresent(Bool.self, forKey: .displacedPrevious)
        previousWindow = try c.decodeIfPresent(AttachedWindow.self, forKey: .previousWindow)
    }
}

/// Another window, in a `WindowAttachAck`: `{label?, remote?, attachedAtMs?}`.
public struct AttachedWindow: Codable, Equatable, Sendable {
    public var label: String?
    public var remote: Bool?
    public var attachedAtMs: Int64?

    public init(label: String? = nil, remote: Bool? = nil, attachedAtMs: Int64? = nil) {
        self.label = label
        self.remote = remote
        self.attachedAtMs = attachedAtMs
    }
}

/// ForwardRequest (0x24): `{reqId, restricted, peerPid, callerPane?, request}`.
public struct ForwardRequestMessage: Codable, Equatable, Sendable {
    public var reqId: Int
    public var restricted: Bool
    public var peerPid: Int64
    public var callerPane: String?
    public var request: [String: JSONValue]

    public init(reqId: Int, restricted: Bool = false, peerPid: Int64 = 0,
                callerPane: String? = nil, request: [String: JSONValue]) {
        self.reqId = reqId
        self.restricted = restricted
        self.peerPid = peerPid
        self.callerPane = callerPane
        self.request = request
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        reqId = try c.decodeIfPresent(Int.self, forKey: .reqId) ?? 0
        restricted = try c.decodeIfPresent(Bool.self, forKey: .restricted) ?? false
        peerPid = try c.decodeIfPresent(Int64.self, forKey: .peerPid) ?? 0
        callerPane = try c.decodeIfPresent(String.self, forKey: .callerPane)
        request = try c.decodeIfPresent([String: JSONValue].self, forKey: .request) ?? [:]
    }
}

/// ForwardResponse (0x25): `{reqId, response}`.
public struct ForwardResponseMessage: Codable, Equatable, Sendable {
    public var reqId: Int
    public var response: [String: JSONValue]

    public init(reqId: Int, response: [String: JSONValue]) {
        self.reqId = reqId
        self.response = response
    }
}

/// An arbitrary JSON value, for the free-form `meta` object.
public enum JSONValue: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .number(let n):
            // Integral numbers are written without a fraction, as Qt does.
            if n.rounded() == n, abs(n) < 1e15 { try c.encode(Int64(n)) } else { try c.encode(n) }
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }

    public var stringValue: String? {
        guard case .string(let s) = self else { return nil }
        return s
    }

    public var boolValue: Bool? {
        guard case .bool(let b) = self else { return nil }
        return b
    }

    public var doubleValue: Double? {
        guard case .number(let n) = self else { return nil }
        return n
    }

    public var intValue: Int? {
        guard case .number(let n) = self, n.rounded() == n, abs(n) < 1e15 else { return nil }
        return Int(n)
    }

    public var int64Value: Int64? {
        guard case .number(let n) = self, n.rounded() == n, abs(n) < 1e15 else { return nil }
        return Int64(n)
    }

    public var arrayValue: [JSONValue]? {
        guard case .array(let a) = self else { return nil }
        return a
    }

    public var objectValue: [String: JSONValue]? {
        guard case .object(let o) = self else { return nil }
        return o
    }
}

// MARK: - Helpers

private func clampUInt16(_ v: Int) -> UInt16 {
    UInt16(min(max(v, 0), 65535))
}

private func encodeJSON<T: Encodable>(_ value: T) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(value)
}

private func decodeJSON<T: Decodable>(_ type: FrameType, _ payload: Data) throws -> T {
    do {
        return try JSONDecoder().decode(T.self, from: payload)
    } catch {
        throw DaemonProtocolError.malformedPayload(type, "invalid JSON: \(error)")
    }
}
