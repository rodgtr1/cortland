import Foundation

/// An mtime-keyed, on-disk cache over the Session Recall log scan, so
/// re-opening the session list is near-instant instead of re-parsing every
/// Claude/Codex log file each time.
///
/// Stateless by design: every method takes the roots and a cache-file `URL`
/// and returns values, reading/writing the JSON on each call. There is no
/// shared mutable state, so the type is safe to call off the main thread even
/// though the `Cortland` module defaults to `@MainActor` (see `Package.swift`
/// `.defaultIsolation(MainActor.self)`). It builds ON `SessionLogScanner` and
/// never duplicates the JSONL parsing.
nonisolated enum SessionRecallCache {
    /// One cached session: the parsed `SessionRecord` plus the source log
    /// file's path and last-seen modification time, which is the freshness key.
    nonisolated struct Entry: Codable, Sendable, Equatable {
        var path: String
        var mtime: Date
        var record: SessionRecord
        /// A locally-generated title for this session (Codex only), persisted
        /// separately from the parsed `record` so it survives re-parses and can
        /// be set without re-scanning. Overlaid onto `record.generatedTitle`
        /// when the cache hands records back. Optional, so caches written before
        /// this field still decode (missing key → nil).
        var generatedTitle: String? = nil
        /// For an agy session, the modification time of agy's conversation
        /// index when the record was parsed: its cwd and title live there, so
        /// a newer index re-parses the record even when the transcript is
        /// unchanged. Nil for other agents (and caches written before this).
        var summariesMTime: Date? = nil
        /// The `recordVersion` that parsed `record`; nil in caches written
        /// before it existed.
        var recordVersion: Int? = nil
    }

    /// Bumped when the scanner starts recording something new, so records
    /// cached without it are re-parsed once even though their log is unchanged.
    /// 1 added `lastPrompt` and `lastActivity`.
    private static let recordVersion = 1

    /// The whole persisted cache. A wrapper struct (rather than a bare array)
    /// leaves room to bump a schema version later without breaking decoding.
    nonisolated struct Snapshot: Codable, Sendable, Equatable {
        var entries: [Entry]

        init(entries: [Entry] = []) {
            self.entries = entries
        }
    }

    /// Serializes the cache file's read-modify-write between the Session
    /// Recall refresh and the titlers that store into it from other queues.
    private static let lock = NSLock()

    // MARK: - Public API

    /// Refresh the unified session list against the two roots, re-parsing only
    /// what changed:
    /// - unchanged files (same mtime as the cache) reuse their cached record,
    /// - new or modified files, and records from an older `recordVersion`, are
    ///   re-parsed,
    /// - files that no longer exist are dropped (they aren't rediscovered).
    ///
    /// The updated cache is written back to `cacheURL` and the fresh unified
    /// list is returned.
    static func refresh(
        claudeProjectsRoot: URL,
        codexSessionsRoot: URL,
        agyRoot: URL? = nil,
        agySandboxes: [URL] = [],
        piSessionsRoot: URL? = nil,
        cacheURL: URL,
        fileManager: FileManager = .default
    ) -> [SessionRecord] {
        let previous = load(from: cacheURL, fileManager: fileManager)
        var byPath: [String: Entry] = [:]
        for entry in previous.entries { byPath[entry.path] = entry }

        let logs = SessionLogScanner.discoverLogs(
            claudeProjectsRoot: claudeProjectsRoot,
            codexSessionsRoot: codexSessionsRoot,
            agyRoot: agyRoot,
            agySandboxes: agySandboxes,
            piSessionsRoot: piSessionsRoot,
            fileManager: fileManager
        )
        var summariesMTimes: [String: Date] = [:]
        for root in [agyRoot].compactMap({ $0 }) + agySandboxes {
            summariesMTimes[root.path] = summariesModificationDate(agyRoot: root, fileManager: fileManager)
        }

        var entries: [Entry] = []
        for log in logs {
            let path = log.url.path
            let mtime = fileModificationDate(of: log.url, fileManager: fileManager)
            let indexMTime = log.agent == .agy ? summariesMTimes[AgySessionLog.root(ofTranscript: log.url).path] : nil

            if let mtime,
               let cached = byPath[path],
               cached.recordVersion == recordVersion,
               sameMTime(cached.mtime, mtime),
               sameMTime(cached.summariesMTime, indexMTime) {
                // Unchanged since last scan: reuse the cached record, no parse.
                entries.append(cached)
                continue
            }

            // New, modified, or un-stattable: re-parse.
            guard let record = SessionLogScanner.parse(log, fileManager: fileManager) else { continue }
            // A title is made from the first prompt, which a growing log keeps,
            // so it outlives the re-parse.
            var entry = Entry(path: path, mtime: mtime ?? Date(timeIntervalSince1970: 0), record: record)
            entry.generatedTitle = byPath[path]?.generatedTitle
            entry.summariesMTime = indexMTime
            entry.recordVersion = recordVersion
            entries.append(entry)
        }

        // A title stored while the scan ran is in the file now, not in
        // `previous`; read it again under the lock so the save keeps it.
        lock.lock()
        defer { lock.unlock() }
        let current = load(from: cacheURL, fileManager: fileManager)
        var storedTitles: [String: String] = [:]
        for entry in current.entries {
            if let title = entry.generatedTitle, !title.isEmpty { storedTitles[entry.path] = title }
        }
        let scanned = Set(entries.map(\.path))
        for index in entries.indices {
            if let title = storedTitles[entries[index].path] { entries[index].generatedTitle = title }
        }
        // A live session titled before any scan found it stays until a scan
        // sees it or its log is gone.
        for entry in current.entries where !scanned.contains(entry.path) && storedTitles[entry.path] != nil
            && fileManager.fileExists(atPath: entry.path) {
            entries.append(entry)
        }
        save(Snapshot(entries: entries), to: cacheURL, fileManager: fileManager)
        return entries.map(recordWithGeneratedTitle)
    }

    /// Set (or overwrite) the locally-generated title for the entry at
    /// `logPath`, then persist. When no entry matches the path, a live session
    /// Session Recall hasn't scanned yet is parsed as `agent` and added, so its
    /// title isn't lost; with no `agent` (or a log that won't parse, e.g. one
    /// deleted between scan and title generation) it is a no-op. Cheap read-
    /// modify-write of the whole snapshot: the file is small and titling is a
    /// rare, background trickle, so there's no need for anything finer-grained.
    static func storeGeneratedTitle(
        _ title: String,
        forLogPath logPath: String,
        cacheURL: URL,
        agent: SessionAgent? = nil,
        fileManager: FileManager = .default
    ) {
        lock.lock()
        defer { lock.unlock() }
        var snapshot = load(from: cacheURL, fileManager: fileManager)
        if let idx = snapshot.entries.firstIndex(where: { $0.path == logPath }) {
            snapshot.entries[idx].generatedTitle = title
        } else {
            guard let agent,
                  let record = SessionLogScanner.parse(
                    SessionLogScanner.DiscoveredLog(url: URL(fileURLWithPath: logPath), agent: agent),
                    fileManager: fileManager
                  ) else { return }
            // No mtime, so the next refresh re-parses it (keeping the title)
            // instead of trusting a record parsed mid-session.
            var entry = Entry(path: logPath, mtime: Date(timeIntervalSince1970: 0), record: record)
            entry.generatedTitle = title
            snapshot.entries.append(entry)
        }
        save(snapshot, to: cacheURL, fileManager: fileManager)
    }

    /// The locally-generated title stored for `logPath`, or nil.
    static func generatedTitle(
        forLogPath logPath: String,
        cacheURL: URL,
        fileManager: FileManager = .default
    ) -> String? {
        load(from: cacheURL, fileManager: fileManager).entries
            .first { $0.path == logPath && !($0.generatedTitle ?? "").isEmpty }?
            .generatedTitle
    }

    /// Overlay an entry's persisted `generatedTitle` onto its record, so callers
    /// read a single `record.generatedTitle`. The entry is the source of truth;
    /// the record's own copy is only what happened to be parsed (nil on a fresh
    /// scan).
    private static func recordWithGeneratedTitle(_ entry: Entry) -> SessionRecord {
        var record = entry.record
        record.generatedTitle = entry.generatedTitle
        return record
    }

    /// Decode the persisted cache, or an empty snapshot when the file is absent
    /// or unreadable/corrupt (a bad cache should degrade to a full re-parse,
    /// never crash).
    static func load(from cacheURL: URL, fileManager: FileManager = .default) -> Snapshot {
        guard let data = try? Data(contentsOf: cacheURL),
              let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data)
        else { return Snapshot() }
        return snapshot
    }

    /// A default cache location under the user's Application Support directory,
    /// for real (non-test) use. Tests pass their own temp `URL`.
    static func defaultCacheURL(fileManager: FileManager = .default) -> URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        return base
            .appendingPathComponent("Cortland", isDirectory: true)
            .appendingPathComponent("session-recall-cache.json")
    }

    // MARK: - Persistence helpers

    private static func save(_ snapshot: Snapshot, to cacheURL: URL, fileManager: FileManager) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(snapshot) else { return }
        try? fileManager.createDirectory(
            at: cacheURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? data.write(to: cacheURL, options: .atomic)
    }

    private static func fileModificationDate(of url: URL, fileManager: FileManager) -> Date? {
        (try? fileManager.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date
    }

    /// The latest change to agy's `conversation_summaries.db`, counting its
    /// write-ahead log (where agy's writes sit until a checkpoint).
    private static func summariesModificationDate(agyRoot: URL, fileManager: FileManager) -> Date? {
        let db = agyRoot.appendingPathComponent("conversation_summaries.db")
        let wal = agyRoot.appendingPathComponent("conversation_summaries.db-wal")
        return [db, wal].compactMap { fileModificationDate(of: $0, fileManager: fileManager) }.max()
    }

    private static func sameMTime(_ a: Date?, _ b: Date?) -> Bool {
        switch (a, b) {
        case (nil, nil): return true
        case let (a?, b?): return sameMTime(a, b)
        default: return false
        }
    }

    /// Compare mtimes with a sub-microsecond tolerance so a JSON float
    /// round-trip of the stored `Date` can never spuriously invalidate an
    /// otherwise-unchanged file. Real edits move the mtime by whole seconds.
    private static func sameMTime(_ a: Date, _ b: Date) -> Bool {
        abs(a.timeIntervalSince1970 - b.timeIntervalSince1970) < 0.000_001
    }
}
