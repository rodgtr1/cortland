import Darwin
import Foundation

/// The device token: a secret every request carries as `Authorization: Bearer
/// <token>`. It's in a file only the person can read, in a folder no sandboxed
/// pane can (Sandbox.swift).
enum ApiToken {
    static func defaultPath(home: String) -> String { home + "/Library/Application Support/Cortland/api-token" }

    /// Nil if the file is missing, empty, or not a private regular file of
    /// ours: readable by others, someone else's, or a link.
    static func read(_ path: String) -> String? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_uid == geteuid(),
              st.st_mode & 0o077 == 0, st.st_size <= 4096 else { return nil }
        var buffer = [UInt8](repeating: 0, count: 4096)
        var length = 0
        while length < buffer.count {
            let n = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress! + length, $0.count - length) }
            if n < 0, errno == EINTR { continue }
            if n <= 0 { break }
            length += n
        }
        let token = String(decoding: buffer[..<length], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : token
    }

    /// The token, made if there's none. One that others could read is replaced.
    static func ensure(_ path: String) -> String? { read(path) ?? rotate(path) }

    /// Puts a new random token in place of the old one. Nil if it can't.
    static func rotate(_ path: String) -> String? {
        var raw = [UInt8](repeating: 0, count: 32)
        arc4random_buf(&raw, raw.count)
        let token = raw.map { String(format: "%02x", $0) }.joined()
        return write(token, to: path) && read(path) == token ? token : nil
    }

    /// Through a private temporary file and a rename: others can't read it even
    /// for a moment, and a link at `path` is replaced, not followed.
    private static func write(_ token: String, to path: String) -> Bool {
        let folder = (path as NSString).deletingLastPathComponent
        if !FileManager.default.fileExists(atPath: folder) {
            guard (try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)) != nil else { return false }
            chmod(folder, 0o700)
        }
        var name = Array((path + ".XXXXXX").utf8CString)
        let fd = mkostemp(&name, O_CLOEXEC)
        guard fd >= 0 else { return false }
        let data = Array((token + "\n").utf8)
        var done = fchmod(fd, 0o600) == 0 && Darwin.write(fd, data, data.count) == data.count && fsync(fd) == 0
        close(fd)
        done = done && rename(name, path) == 0
        if !done { unlink(name) }
        return done
    }

    /// Compares in time that depends only on the lengths: it runs over all of
    /// `secret`, whatever `given` is.
    static func matches(_ given: String, _ secret: String) -> Bool {
        let given = Array(given.utf8), secret = Array(secret.utf8)
        var difference: UInt8 = given.count == secret.count ? 0 : 1
        for i in secret.indices { difference |= (i < given.count ? given[i] : 0) ^ secret[i] }
        return difference == 0
    }
}
