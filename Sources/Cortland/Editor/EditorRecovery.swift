import CortlandCore
import Foundation

/// Copies of unsaved editor buffers, so a crash doesn't lose them: one private
/// file each, named <hash of the file's real path>-<process>-<number>.json.
///
/// Each open editor writes only its own copy, so neither a second pane on the
/// same file nor typing before a found copy is recovered or discarded can
/// overwrite another's edits. A copy whose editor is gone (its process ended,
/// or the editor closed without saving or discarding) is offered when the file
/// is opened again.
///
/// Everything here is for the main thread. Writes happen on a queue, in order,
/// and everything else waits for those under way.
@MainActor
enum EditorRecovery {
    nonisolated struct Copy: Codable, Sendable {
        var version = 1
        /// The real path of the file it's of.
        let path: String
        /// That file's modification date, as the buffer last read or saved it.
        let base: Date?
        let savedAt: Date
        let text: String
    }

    struct Found {
        let file: URL
        let copy: Copy
    }

    /// Tests get a folder of their own, never the person's.
    static var folder = TestProcess.isRunning
        ? FileManager.default.temporaryDirectory.appendingPathComponent("cortland-test-recovery-\(getpid())")
        : URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support/Cortland/recovery")

    private static let queue = DispatchQueue(label: "cortland.editor-recovery", qos: .utility)
    /// The names this process's open editors write.
    private static var claimed: Set<String> = []
    private static var count = 0

    /// The path `url` really leads to, symlinks resolved; nil when there's no such file.
    static func realPath(of url: URL) -> String? {
        guard let resolved = realpath(url.path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Where a new editor of `path` keeps its copy, its own until released.
    static func claim(_ path: String) -> URL {
        count += 1
        let name = "\(key(path))-\(ownToken)-\(count).json"
        claimed.insert(name)
        return folder.appendingPathComponent(name)
    }

    /// The editor is gone: what it left, if anything, can be offered now.
    static func release(_ file: URL) {
        claimed.remove(file.lastPathComponent)
    }

    static func write(_ copy: Copy, to file: URL) {
        queue.async { save(copy, to: file) }
    }

    /// The same, done when it returns; false when it couldn't be written.
    static func writeNow(_ copy: Copy, to file: URL) -> Bool {
        queue.sync { save(copy, to: file) }
    }

    static func remove(_ file: URL) {
        queue.sync {
            guard unlink(file.path) != 0, errno != ENOENT else { return }
            Log.error("Couldn't delete a copy of unsaved edits: \(String(cString: strerror(errno)))", category: "editor")
        }
    }

    /// Waits for the writes under way.
    static func flush() {
        queue.sync {}
    }

    /// The copies of `path` that no open editor is writing, newest first.
    static func orphans(of path: String) -> [Found] {
        flush()
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names
            .filter { $0.hasPrefix(key(path) + "-") && $0.hasSuffix(".json") && !isLive($0) }
            .compactMap { name in
                let file = folder.appendingPathComponent(name)
                guard let data = try? Data(contentsOf: file),
                      let copy = try? JSONDecoder().decode(Copy.self, from: data),
                      copy.version == 1, copy.path == path else { return nil }
                return Found(file: file, copy: copy)
            }
            .sorted { $0.copy.savedAt > $1.copy.savedAt }
    }

    private static func key(_ path: String) -> String {
        Verify.sha256(Data(path.utf8))
    }

    /// Whether an open editor writes the copy with this name.
    private static func isLive(_ name: String) -> Bool {
        let parts = name.split(separator: "-")
        guard parts.count == 3 else { return false }
        let token = String(parts[1])
        if token == ownToken { return claimed.contains(name) }
        guard let pid = token.split(separator: ".").first.flatMap({ pid_t($0) }) else { return false }
        return processToken(pid) == token
    }

    private static let ownToken = processToken(getpid()) ?? "\(getpid()).0"

    /// "<pid>.<when it started>", so a reused pid isn't taken for the process
    /// that had it before; nil when there's no such process.
    private static func processToken(_ pid: pid_t) -> String? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard pid > 0, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return "\(pid).\(info.pbi_start_tvsec).\(info.pbi_start_tvusec)"
    }

    @discardableResult
    private nonisolated static func save(_ copy: Copy, to file: URL) -> Bool {
        let folder = file.deletingLastPathComponent()
        do {
            let fm = FileManager.default
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
            try AtomicFile.replace(file, with: JSONEncoder().encode(copy), permissions: 0o600)
            return true
        } catch {
            Log.error("Couldn't save unsaved edits for recovery in \(folder.path): \(error.localizedDescription)", category: "editor")
            return false
        }
    }
}
