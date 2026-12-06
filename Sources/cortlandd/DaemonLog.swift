import Darwin
import Foundation

/// ~/Library/Logs/Cortland/cortlandd.log, rotated at 1 MiB to cortlandd.log.1.
enum DaemonLog {
    private static let maxBytes = 1024 * 1024

    static func write(_ message: String) {
        let home = getenv("HOME").map { String(cString: $0) } ?? NSHomeDirectory()
        let dir = home + "/Library/Logs/Cortland"
        let path = dir + "/cortlandd.log"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        var st = stat()
        if stat(path, &st) == 0, st.st_size >= maxBytes { rename(path, path + ".1") }
        let fd = open(path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        defer { close(fd) }
        let time = ISO8601DateFormatter.string(from: Date(), timeZone: TimeZone(identifier: "UTC")!,
                                               formatOptions: [.withInternetDateTime, .withFractionalSeconds])
        let line = Array("\(time) [pid=\(getpid())] \(message)\n".utf8)
        _ = Darwin.write(fd, line, line.count)
    }
}
