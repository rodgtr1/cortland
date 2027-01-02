import Foundation

/// What was made of each file, kept until the file changes: its identity, size
/// or times, as the system has them to the nanosecond.
final class FileCache<Value: Sendable>: @unchecked Sendable {
    private struct Stamp: Equatable {
        let device: dev_t, inode: ino_t, size: off_t
        let modified: [Int], changed: [Int]

        init(_ s: stat) {
            (device, inode, size) = (s.st_dev, s.st_ino, s.st_size)
            modified = [s.st_mtimespec.tv_sec, s.st_mtimespec.tv_nsec]
            changed = [s.st_ctimespec.tv_sec, s.st_ctimespec.tv_nsec]
        }
    }

    private let limit: Int
    private let lock = NSLock()
    private var kept: [String: (stamp: Stamp, value: Value)] = [:]

    /// Past `limit` files it starts over, so deleted ones don't add up.
    init(limit: Int = 5000) { self.limit = limit }

    /// `path`'s value, made by `make` when the file is new or changed. Nil, and
    /// not kept, when the file isn't there or `make` can't read it.
    func value(_ path: String, _ make: () -> Value?) -> Value? {
        var s = stat()
        guard stat(path, &s) == 0 else {
            lock.withLock { _ = kept.removeValue(forKey: path) }
            return nil
        }
        // Taken before the read: a change during it makes the next stamp differ.
        let stamp = Stamp(s)
        if let have = lock.withLock({ kept[path] }), have.stamp == stamp { return have.value }
        guard let value = make() else { return nil }
        lock.withLock {
            if kept.count >= limit { kept = [:] }
            kept[path] = (stamp, value)
        }
        return value
    }
}
