import Darwin

/// Kernel queries about a session's processes (Linux's ptyutil reads /proc).
enum ProcessQueries {
    static func name(_ pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: 256)
        guard pid > 0, proc_name(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
        return buf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    }

    /// Nil for a child that hasn't reached its exec yet: it is still a copy of
    /// cortlandd, so it may be in cortlandd's directory and not its own.
    static func workingDirectory(_ pid: pid_t) -> String? {
        guard pid > 0, executable(pid) != executable(getpid()) else { return nil }
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard pid > 0, proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = withUnsafeBytes(of: &info.pvi_cdir.vip_path) {
            String(cString: $0.bindMemory(to: CChar.self).baseAddress!)
        }
        return path.isEmpty ? nil : path
    }

    private static func executable(_ pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
        return buf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    }

    /// Linux's ptyutil::isProcessBusy: anything but a bare shell sitting at its
    /// prompt with no stopped job.
    static func isBusy(root: pid_t, foreground: pid_t, isCommandPane: Bool) -> Bool {
        if isCommandPane { return true }
        guard root > 0 else { return false }
        if foreground > 0, foreground != root { return true }
        return !isBareShell(root) || hasStoppedJob(root)
    }

    /// True only when `pid` is a live non-shell process (or a shell running `-c`).
    /// Fails closed (false) if the process cannot be inspected or is a bare shell.
    static func isRunningNonShellCommand(_ pid: pid_t) -> Bool {
        guard pid > 0, let procName = name(pid), !procName.isEmpty else { return false }
        if !shells.contains(procName) { return true }
        let argv = arguments(pid)
        guard !argv.isEmpty else { return false }
        for arg in argv.dropFirst() {
            if arg == "--" { break }
            if commandFlags.contains(arg) { return true }
        }
        return false
    }

    private static let shells: Set<String> = [
        "bash", "zsh", "fish", "sh", "dash", "ash", "ksh", "mksh", "tcsh", "csh", "nu", "elvish", "xonsh", "pwsh",
    ]
    private static let commandFlags: Set<String> = ["-c", "-lc", "-ic", "-cl", "-ci", "-ilc", "-lic", "--command"]

    private static func isBareShell(_ pid: pid_t) -> Bool {
        guard let name = name(pid), shells.contains(name) else { return false }
        // Unreadable while the process is in exec: not known to be a bare shell.
        let argv = arguments(pid)
        if argv.isEmpty { return false }
        for arg in argv.dropFirst() {
            if arg == "--" { break }
            if commandFlags.contains(arg) { return false }
        }
        return true
    }

    /// The process's argv, from KERN_PROCARGS2: int32 argc, the executable path,
    /// NUL padding, then the NUL-terminated arguments.
    private static func arguments(_ pid: pid_t) -> [String] {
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

    private static func hasStoppedJob(_ shell: pid_t) -> Bool {
        var queue = [shell]
        var visited = 0
        while let pid = queue.popLast(), visited < 256 {
            visited += 1
            for child in children(pid) {
                var info = proc_bsdinfo()
                let size = Int32(MemoryLayout<proc_bsdinfo>.size)
                guard proc_pidinfo(child, PROC_PIDTBSDINFO, 0, &info, size) == size else { continue }
                if info.pbi_status == UInt32(SSTOP) { return true }
                queue.append(child)
            }
        }
        return false
    }

    /// Whether process group `group` has a live process in session `session`. Says
    /// no for a group that is all zombies, and for another's that reused the id.
    static func isAlive(group: pid_t, session: pid_t) -> Bool {
        pids(PROC_PGRP_ONLY, group).contains { getsid($0) == session }
    }

    /// This user's processes that hold the client's end of a connection to
    /// 127.0.0.1:`port` from `clientPort`. None if it has closed it already.
    static func clients(ofLoopbackPort port: UInt16, from clientPort: UInt16) -> [pid_t] {
        /// Filled by `call`, which returns the bytes it wrote, with room for what
        /// is started or opened between asking how many there are and getting them.
        func list<T>(_ empty: T, _ call: (UnsafeMutableRawPointer?, Int32) -> Int32) -> ArraySlice<T> {
            let stride = MemoryLayout<T>.stride
            var items = [T](repeating: empty, count: Int(max(call(nil, 0), 0)) / stride + 64)
            let bytes = items.withUnsafeMutableBytes { call($0.baseAddress, Int32($0.count)) }
            return items[..<(Int(max(bytes, 0)) / stride)]
        }
        let loopback = INADDR_LOOPBACK.bigEndian
        return list(pid_t(0)) { proc_listpids(UInt32(PROC_UID_ONLY), getuid(), $0, $1) }.filter { pid in
            guard pid > 0 else { return false }
            return list(proc_fdinfo()) { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0, $1) }.contains { file in
                var info = socket_fdinfo()
                let size = Int32(MemoryLayout<socket_fdinfo>.size)
                guard file.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET),
                      proc_pidfdinfo(pid, file.proc_fd, PROC_PIDFDSOCKETINFO, &info, size) == size,
                      info.psi.soi_kind == SOCKINFO_TCP else { return false }
                let ends = info.psi.soi_proto.pri_tcp.tcpsi_ini
                return UInt16(truncatingIfNeeded: ends.insi_fport).byteSwapped == port
                    && UInt16(truncatingIfNeeded: ends.insi_lport).byteSwapped == clientPort
                    && ends.insi_faddr.ina_46.i46a_addr4.s_addr == loopback
                    && ends.insi_laddr.ina_46.i46a_addr4.s_addr == loopback
            }
        }
    }

    private static func children(_ pid: pid_t) -> [pid_t] { pids(PROC_PPID_ONLY, pid) }

    private static func pids(_ type: Int32, _ id: pid_t) -> [pid_t] {
        var pids = [pid_t](repeating: 0, count: 256)
        let bytes = proc_listpids(UInt32(type), UInt32(id), &pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard bytes > 0 else { return [] }
        return pids.prefix(Int(bytes) / MemoryLayout<pid_t>.size).filter { $0 > 0 }
    }
}
