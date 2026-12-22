import Darwin
import Foundation

/// Claude Code's Stop with a background command still going (a Bash call run
/// in the background, a Monitor): the turn ended, but Claude wakes again when
/// that command exits, so the agent isn't done. Each Bash call is a child of
/// the agent process that sources one of Claude's shell snapshots; a
/// foreground one has already returned by the time Stop fires. Linux reads
/// /proc for this (tools/cortland-agent-status.cpp); macOS asks the kernel.
public enum ClaudeBackgroundShell {
    /// What every Bash call's command line names: the shell snapshot it sources.
    static let snapshotMarker = "/shell-snapshots/snapshot-"

    /// Whether the agent that ran this hook has a background shell. The hook
    /// may run under `sh -c`: the agent is the first ancestor that isn't a shell.
    public static func isRunning(hookParent: pid_t = getppid()) -> Bool {
        var agent = hookParent
        for _ in 0..<3 where agent > 1 {
            guard let name = name(agent), ["sh", "bash", "dash", "zsh"].contains(name) else { break }
            agent = parent(of: agent)
        }
        guard agent > 1 else { return false }
        return hasSnapshotChild(agent)
    }

    /// Whether a direct child of `pid` sources one of Claude's shell snapshots.
    public static func hasSnapshotChild(_ pid: pid_t) -> Bool {
        children(of: pid).contains { arguments($0).contains { $0.contains(snapshotMarker) } }
    }

    static func name(_ pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: 256)
        guard pid > 0, proc_name(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
        return buf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    }

    static func parent(of pid: pid_t) -> pid_t {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return 0 }
        return pid_t(info.pbi_ppid)
    }

    static func children(of pid: pid_t) -> [pid_t] {
        var pids = [pid_t](repeating: 0, count: 512)
        let bytes = proc_listpids(UInt32(PROC_PPID_ONLY), UInt32(pid), &pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard bytes > 0 else { return [] }
        return pids.prefix(Int(bytes) / MemoryLayout<pid_t>.size).filter { $0 > 0 }
    }

    /// The process's argv, from KERN_PROCARGS2: int32 argc, the executable path,
    /// NUL padding, then the NUL-terminated arguments.
    static func arguments(_ pid: pid_t) -> [String] {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return [] }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > 4 else { return [] }
        let argc = Int(buf.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        let body = buf[4..<size]
        let afterPath = body.drop(while: { $0 != 0 }).drop(while: { $0 == 0 })
        return afterPath.split(separator: 0, maxSplits: max(argc, 0), omittingEmptySubsequences: false)
            .prefix(argc).map { String(decoding: $0, as: UTF8.self) }
    }
}

extension AgentStatusReport {
    /// Claude Code's Stop (a `done` whose payload has `transcript_path`) while
    /// a background command still runs is `busy`: Claude wakes again when it
    /// exits. `hasBackgroundShell` is asked only for such a Stop.
    public static func claudeStatus(requested: Status, payload: [String: Any],
                                    hasBackgroundShell: () -> Bool) -> Status {
        // A turn ended by an API error (StopFailure) reads done; if Claude wakes
        // again, its next hook marks it busy.
        guard requested == .done, payload["terminationReason"] == nil,
              payload["hook_event_name"] as? String != "StopFailure",
              payload["transcript_path"] != nil, hasBackgroundShell() else { return requested }
        return .busy
    }
}
