import Darwin
import Foundation

/// ~/Library/Logs/Cortland/api.log: a line per command, per caller refused, and
/// when it starts or stops listening. Never the token or a message's text.
struct ApiLog {
    let path: String

    static func defaultPath(home: String) -> String { home + "/Library/Logs/Cortland/api.log" }

    func command(login: String, action: String, pane: String) {
        write("login=\(Self.field(login)) action=\(Self.field(action)) pane=\(pane.isEmpty ? "-" : Self.field(pane))")
    }

    func write(_ message: String) {
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let fd = open(path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        defer { close(fd) }
        let time = ISO8601DateFormatter.string(from: Date(), timeZone: TimeZone(identifier: "UTC")!,
                                               formatOptions: [.withInternetDateTime, .withFractionalSeconds])
        let line = Array("\(time) \(message)\n".utf8)
        _ = Darwin.write(fd, line, line.count)
    }

    /// On one line, whatever it holds.
    static func field(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.map {
            CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) ? " " : $0
        })).trimmingCharacters(in: .whitespaces)
    }
}
