import CortlandCore
import CryptoKit
import Darwin
import Foundation

/// One window per host on this Mac: the first holds a lock file with its pid
/// in it, and a later one asks it to come forward (SIGUSR1) and leaves.
nonisolated final class RemoteWindowLock {
    private let fd: Int32

    private init(fd: Int32) { self.fd = fd }

    deinit { close(fd) }

    static let directory = NSHomeDirectory() + "/Library/Application Support/Cortland/remote"

    /// Hosts are told apart by what they connect to, whatever they're called.
    static func path(for host: RemoteHost, in directory: String = directory) -> String {
        let key = host.transport == "command" ? "command:" + host.name : "ssh:" + host.host
        let digest = SHA256.hash(data: Data(key.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return directory + "/" + digest + ".lock"
    }

    /// The lock, or the pid of the window that has it (0 when it can't be
    /// read). Nil when there can be no lock file at all.
    static func take(_ path: String) -> Result<RemoteWindowLock, Held>? {
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                 withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return nil }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            defer { close(fd) }
            // Its holder writes the pid just after it takes the lock.
            for _ in 0..<20 {
                var bytes = [UInt8](repeating: 0, count: 16)
                let count = pread(fd, &bytes, bytes.count, 0)
                if count > 0, let pid = pid_t(String(decoding: bytes[..<count], as: UTF8.self)), pid > 0 {
                    return .failure(Held(pid: pid))
                }
                usleep(50_000)
            }
            return .failure(Held(pid: 0))
        }
        ftruncate(fd, 0)
        return .success(RemoteWindowLock(fd: fd))
    }

    struct Held: Error, Equatable { let pid: pid_t }

    /// From here on another window's launch can signal this one.
    func publish(pid: pid_t = getpid()) {
        let text = Array(String(pid).utf8)
        pwrite(fd, text, text.count, 0)
    }
}
