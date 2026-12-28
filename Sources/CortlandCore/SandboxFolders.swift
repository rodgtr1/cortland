import CryptoKit
import Darwin
import Foundation

/// The folders that Codex and agy use in sandboxed panes, in place of ~/.codex and
/// ~/.gemini/antigravity-cli, which hold every project's conversations together
/// (`SandboxCodex`, `SandboxAgy`). Each workspace has one, kept between its panes:
///
///     <base>/<hash of the workspace's path>/workspace.json   whose it is
///                                          /codex            what Codex sees
///                                          /agy/<n>/.gemini  what agy sees
///
/// No pane can reach the base but for its own workspace's `codex` and `.gemini`.
/// Whatever is in those is taken as written by the sandbox: it's opened by
/// descriptor and never through a link, and what's put there is made outside it
/// first and renamed in.
enum SandboxFolders {
    typealias Descriptor = SandboxSessions.Descriptor

    struct Workspace: Codable, Equatable {
        var home: String
        /// Empty when a pane has none.
        var root: String
    }

    static let inHome = "/Library/Application Support/Cortland/sandbox-agents"
    static func base(home: String) -> String { Sandbox.realPath(home) + inHome }

    static func folder(_ w: Workspace) -> String {
        base(home: w.home) + "/" + (w.root.isEmpty ? "none" : String(digest(Data(w.root.utf8)).prefix(24)))
    }

    /// Makes the workspace's folder, and `part` in it. Nil when it can't.
    static func make(_ w: Workspace, _ part: String) -> String? {
        let folder = folder(w)
        SandboxSessions.makeFolder(folder + "/" + part)
        guard SandboxSessions.openFolder(folder + "/" + part) != nil, let about = try? JSONEncoder().encode(w),
              save(folder + "/workspace.json", about) else { return nil }
        return folder
    }

    static func workspace(of folder: String) -> Workspace? {
        FileManager.default.contents(atPath: folder + "/workspace.json")
            .flatMap { try? JSONDecoder().decode(Workspace.self, from: $0) }
    }

    /// The workspaces' folders that have a `part`.
    static func all(home: String, with part: String) -> [String] {
        Sandbox.folders(in: base(home: home)).filter { SandboxSessions.openFolder($0 + "/" + part) != nil }
    }

    /// Deletes the folder of a workspace that's gone from disk and hasn't been used
    /// for a day, once neither agent has anything in it.
    static func removeIfUnused(_ folder: String) {
        guard Set(Sandbox.contents(of: folder).keys).isSubset(of: ["workspace.json", "aside"]) else { return }
        try? FileManager.default.removeItem(atPath: folder)
    }

    /// `workspace.json` is written anew at each start.
    static func isGone(_ w: Workspace, _ folder: String, unusedFor age: TimeInterval) -> Bool {
        var info = stat()
        guard !w.root.isEmpty, !SandboxSessions.exists(w.root), lstat(folder + "/workspace.json", &info) == 0 else { return false }
        return Date().timeIntervalSince1970 - Double(info.st_mtimespec.tv_sec) >= age
    }

    /// For the person, about a conversation only an ordinary pane has.
    static let turnOff = "New panes start sandboxed now: to resume it, turn that off in Preferences, under Agents."

    // MARK: - Files

    static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    /// Replaces `path` whole, readable by this user only.
    static func save(_ path: String, _ data: Data) -> Bool {
        let parent = (path as NSString).deletingLastPathComponent
        guard let folder = SandboxSessions.openFolder(parent) else { return false }
        return save((path as NSString).lastPathComponent, data, in: folder, staging: parent)
    }

    /// The same for a file in a folder a sandbox can write: written in `staging`,
    /// which it can't, on the same volume, and renamed in.
    static func save(_ name: String, _ data: Data, in folder: Descriptor, staging: String) -> Bool {
        let new = staging + "/.new-" + UUID().uuidString
        guard let out = Descriptor(open(new, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)) else { return false }
        defer { unlink(new) }
        guard (try? FileHandle(fileDescriptor: out.fd).write(contentsOf: data)) != nil else { return false }
        return renameat(AT_FDCWD, new, folder.fd, name) == 0
    }

    /// A regular file, up to `limit`; `gone` only when it surely isn't there. Links
    /// are followed only for the person's own files, never for a sandbox's.
    static func read(_ path: String, in folder: Descriptor? = nil, limit: Int = 4 << 20) -> (data: Data?, gone: Bool) {
        let flags = O_RDONLY | O_NONBLOCK | O_CLOEXEC | (folder == nil ? 0 : O_NOFOLLOW)
        guard let held = Descriptor(openat(folder?.fd ?? AT_FDCWD, path, flags)) else { return (nil, errno == ENOENT) }
        guard let info = held.info, info.st_mode & S_IFMT == S_IFREG, info.st_size <= limit else { return (nil, false) }
        return (try? FileHandle(fileDescriptor: held.fd).read(upToCount: limit) ?? Data(), false)
    }

    /// Makes `item`, a path in `own`, a link to `target`; without a target, no link.
    /// Anything else a sandbox put on the way is kept in `<folder>/aside`.
    static func setLink(_ item: String, to target: String?, in own: Descriptor, folder: String) {
        var at = own, parts = item.split(separator: "/").map(String.init)
        guard let name = parts.popLast() else { return }
        for part in parts {
            if let there = SandboxSessions.info(part, in: at), there.st_mode & S_IFMT != S_IFDIR { setAside(part, in: at, folder: folder) }
            if target != nil { mkdirat(at.fd, part, 0o700) }
            guard let next = SandboxSessions.openFolder(part, in: at) else { return }
            at = next
        }
        if let there = SandboxSessions.info(name, in: at) {
            if there.st_mode & S_IFMT == S_IFLNK {
                if linkTarget(name, in: at) == target { return }
                unlinkat(at.fd, name, 0)
            } else if target != nil {
                setAside(name, in: at, folder: folder)
            }
        }
        if let target { symlinkat(target, at.fd, name) }
    }

    /// The links right in a folder: some may be to what the person has since deleted.
    static func links(in folder: Descriptor) -> [String] {
        SandboxSessions.entries(folder).filter { (SandboxSessions.info($0, in: folder)?.st_mode ?? 0) & S_IFMT == S_IFLNK }
    }

    static func linkTarget(_ name: String, in folder: Descriptor) -> String? {
        var buffer = [UInt8](repeating: 0, count: Int(PATH_MAX))
        let count = buffer.withUnsafeMutableBytes { readlinkat(folder.fd, name, $0.baseAddress, $0.count) }
        return count > 0 ? String(decoding: buffer.prefix(count), as: UTF8.self) : nil
    }

    static func setAside(_ name: String, in at: Descriptor, folder: String) {
        SandboxSessions.makeFolder(folder + "/aside")
        guard let aside = SandboxSessions.openFolder(folder + "/aside") else { return }
        renameat(at.fd, name, aside.fd, UUID().uuidString)
    }

    /// Holds a lock file while it lives. Nil when it can't be made or, without
    /// `wait`, when another has it.
    static func lock(_ path: String, wait: Bool = true) -> Descriptor? {
        guard let held = Descriptor(open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)) else { return nil }
        while flock(held.fd, LOCK_EX | (wait ? 0 : LOCK_NB)) != 0 { if errno != EINTR { return nil } }
        return held
    }
}
