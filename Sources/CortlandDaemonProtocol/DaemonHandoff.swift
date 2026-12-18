import Darwin
import Foundation

// Live upgrade (`cortlandd --takeover`), as in cortland-linux's docs/cortlandd.md
// "Live Upgrade Handoff". The frames keep Linux's codes and JSON field names.
//
//   New → Old  HandoffRequest {buildId}
//   Old → New  HandoffBegin {ok, sessionCount?, error?}
//   Old → New  per session: HandoffSession {…, fdCount, hasMasterFd}, then one
//              1-byte SCM_RIGHTS message with the PTY master when fdCount > 0,
//              then HandoffReplay chunks until replayBytes have come
//   Old → New  HandoffState {tasks, parentOf, approvals, …}, then one SCM_RIGHTS
//              message per pending approval (the waiting hook's connection)
//   Old → New  HandoffEnd
//   New → Old  HandoffCommit: the point of no return
//   Old → New  HandoffAck {ok, error?}, sent as soon as the terminals are released
//
// Handoff frames never go through `DaemonMessage`: both ends read them exactly,
// one frame at a time, so a descriptor message is never read as frame bytes.

public enum HandoffFrame: UInt8, Sendable, CaseIterable {
    case request = 0x11
    case begin = 0x12
    case session = 0x13
    case replay = 0x14
    case end = 0x15
    case commit = 0x16
    case ack = 0x17
    case state = 0x18
}

/// The build a daemon reports in HelloAck, and the one the app expects.
public enum DaemonBuild {
    /// `$CORTLAND_DAEMON_BUILD_ID`, else the bundle's version and build number,
    /// else "dev". cortlandd sits in the app's Contents/MacOS, so both read the
    /// same Info.plist.
    public static func id(environment: [String: String] = ProcessInfo.processInfo.environment,
                          bundle: Bundle = .main) -> String {
        if let id = environment["CORTLAND_DAEMON_BUILD_ID"], !id.isEmpty { return id }
        guard let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              !version.isEmpty else { return "dev" }
        if let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String, !build.isEmpty, build != version {
            return "\(version) (\(build))"
        }
        return version
    }
}

public struct HandoffIOError: Error, CustomStringConvertible, Sendable {
    public let description: String
    public init(_ description: String) { self.description = description }
}

/// Blocking, bounded I/O on the handoff connection.
public enum HandoffIO {
    /// Waits until `fd` is readable (or writable), at most `timeoutMs`.
    static func wait(_ fd: Int32, forWrite: Bool, until deadline: DispatchTime) throws {
        while true {
            let left = Int64(deadline.uptimeNanoseconds) - Int64(DispatchTime.now().uptimeNanoseconds)
            guard left > 0 else { throw HandoffIOError("timed out") }
            var pfd = pollfd(fd: fd, events: Int16(forWrite ? POLLOUT : POLLIN), revents: 0)
            let rc = poll(&pfd, 1, Int32(min(left / 1_000_000 + 1, Int64(Int32.max))))
            if rc > 0 { return }
            if rc < 0, errno != EINTR { throw HandoffIOError("poll: \(String(cString: strerror(errno)))") }
        }
    }

    public static func writeAll(_ fd: Int32, _ data: Data, timeoutMs: Int = 5000) throws {
        let deadline = DispatchTime.now() + .milliseconds(timeoutMs)
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < raw.count {
                let n = Darwin.send(fd, base + sent, raw.count - sent, 0)
                if n > 0 { sent += n; continue }
                if n < 0, errno == EINTR { continue }
                if n < 0, errno == EAGAIN {
                    try wait(fd, forWrite: true, until: deadline)
                    continue
                }
                throw HandoffIOError("write: \(n == 0 ? "closed" : String(cString: strerror(errno)))")
            }
        }
    }

    static func readExactly(_ fd: Int32, _ count: Int, until deadline: DispatchTime) throws -> Data {
        var out = Data(count: count)
        var got = 0
        try out.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            while got < count {
                let n = Darwin.recv(fd, base + got, count - got, 0)
                if n > 0 { got += n; continue }
                if n == 0 { throw HandoffIOError("connection closed") }
                if errno == EINTR { continue }
                if errno == EAGAIN {
                    try wait(fd, forWrite: false, until: deadline)
                    continue
                }
                throw HandoffIOError("read: \(String(cString: strerror(errno)))")
            }
        }
        return out
    }

    public static func writeFrame(_ fd: Int32, _ frame: DaemonFrame, timeoutMs: Int = 5000) throws {
        try writeAll(fd, try frame.encoded(), timeoutMs: timeoutMs)
    }

    public static func writeFrame(_ fd: Int32, _ type: HandoffFrame, json: [String: JSONValue], timeoutMs: Int = 5000) throws {
        let payload = try JSONEncoder().encode(JSONValue.object(json))
        try writeFrame(fd, DaemonFrame(type: type.rawValue, payload: payload), timeoutMs: timeoutMs)
    }

    /// Exactly one frame: never a byte past it.
    public static func readFrame(_ fd: Int32, timeoutMs: Int = 5000) throws -> DaemonFrame {
        let deadline = DispatchTime.now() + .milliseconds(timeoutMs)
        let header = try readExactly(fd, 4, until: deadline)
        let length = readUInt32BE(header, at: header.startIndex)
        guard length >= 1, length <= DaemonProtocol.maxFrameSize else { throw HandoffIOError("bad frame length \(length)") }
        let body = try readExactly(fd, Int(length), until: deadline)
        return DaemonFrame(type: body[body.startIndex], payload: Data(body.dropFirst()))
    }

    public static func json(_ frame: DaemonFrame) -> [String: JSONValue] {
        (try? JSONDecoder().decode(JSONValue.self, from: frame.payload))?.objectValue ?? [:]
    }

    // MARK: - SCM_RIGHTS

    /// `CMSG_ALIGN` on Darwin: to 4 bytes.
    private static func align(_ n: Int) -> Int { (n + 3) & ~3 }
    private static var headerSpace: Int { align(MemoryLayout<cmsghdr>.size) }

    /// Sends `fds` with one byte of data. The descriptors stay open here.
    public static func sendFds(_ socket: Int32, _ fds: [Int32], timeoutMs: Int = 5000) throws {
        guard !fds.isEmpty else { return }
        let dataBytes = fds.count * MemoryLayout<Int32>.size
        let space = headerSpace + align(dataBytes)
        var control = [UInt8](repeating: 0, count: space)
        var byte: UInt8 = 0
        let deadline = DispatchTime.now() + .milliseconds(timeoutMs)
        while true {
            let n = control.withUnsafeMutableBytes { ctl -> Int in
                let header = ctl.baseAddress!.assumingMemoryBound(to: cmsghdr.self)
                header.pointee.cmsg_len = socklen_t(headerSpace + dataBytes)
                header.pointee.cmsg_level = SOL_SOCKET
                header.pointee.cmsg_type = SCM_RIGHTS
                fds.withUnsafeBytes { src in
                    (ctl.baseAddress! + headerSpace).copyMemory(from: src.baseAddress!, byteCount: dataBytes)
                }
                return withUnsafeMutablePointer(to: &byte) { bytePtr in
                    var iov = iovec(iov_base: UnsafeMutableRawPointer(bytePtr), iov_len: 1)
                    return withUnsafeMutablePointer(to: &iov) { iovPtr in
                        var msg = msghdr(msg_name: nil, msg_namelen: 0, msg_iov: iovPtr, msg_iovlen: 1,
                                         msg_control: ctl.baseAddress, msg_controllen: socklen_t(space), msg_flags: 0)
                        return Darwin.sendmsg(socket, &msg, 0)
                    }
                }
            }
            if n == 1 { return }
            if n < 0, errno == EINTR { continue }
            if n < 0, errno == EAGAIN {
                try wait(socket, forWrite: true, until: deadline)
                continue
            }
            throw HandoffIOError("sendmsg: \(String(cString: strerror(errno)))")
        }
    }

    /// Receives the one-byte message `sendFds` sent, with its descriptors (close-on-exec).
    public static func receiveFds(_ socket: Int32, count: Int, timeoutMs: Int = 5000) throws -> [Int32] {
        guard count > 0 else { return [] }
        let dataBytes = count * MemoryLayout<Int32>.size
        let space = headerSpace + align(dataBytes)
        var control = [UInt8](repeating: 0, count: space)
        var byte: UInt8 = 0
        let deadline = DispatchTime.now() + .milliseconds(timeoutMs)
        while true {
            var received: [Int32] = []
            var truncated = false
            let n = control.withUnsafeMutableBytes { ctl -> Int in
                let n = withUnsafeMutablePointer(to: &byte) { bytePtr in
                    var iov = iovec(iov_base: UnsafeMutableRawPointer(bytePtr), iov_len: 1)
                    return withUnsafeMutablePointer(to: &iov) { iovPtr -> Int in
                        var msg = msghdr(msg_name: nil, msg_namelen: 0, msg_iov: iovPtr, msg_iovlen: 1,
                                         msg_control: ctl.baseAddress, msg_controllen: socklen_t(space), msg_flags: 0)
                        let n = Darwin.recvmsg(socket, &msg, 0)
                        truncated = msg.msg_flags & MSG_CTRUNC != 0
                        return n
                    }
                }
                guard n == 1 else { return n }
                let header = ctl.baseAddress!.assumingMemoryBound(to: cmsghdr.self)
                guard header.pointee.cmsg_level == SOL_SOCKET, header.pointee.cmsg_type == SCM_RIGHTS else { return n }
                let got = (Int(header.pointee.cmsg_len) - headerSpace) / MemoryLayout<Int32>.size
                let data = ctl.baseAddress! + headerSpace
                for index in 0..<max(0, min(got, count)) {
                    received.append(data.load(fromByteOffset: index * MemoryLayout<Int32>.size, as: Int32.self))
                }
                return n
            }
            if n == 1 {
                for fd in received { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
                guard received.count == count, !truncated else {
                    received.forEach { close($0) }
                    throw HandoffIOError("expected \(count) descriptors, got \(received.count)")
                }
                return received
            }
            if n == 0 { throw HandoffIOError("connection closed") }
            if errno == EINTR { continue }
            if errno == EAGAIN {
                try wait(socket, forWrite: false, until: deadline)
                continue
            }
            throw HandoffIOError("recvmsg: \(String(cString: strerror(errno)))")
        }
    }
}
