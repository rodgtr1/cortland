import Foundation

/// One saved working tree: the state a pane's repository was in when an agent
/// in that pane started a turn. Stored as a commit under
/// `refs/worktree/cortland/turns/<pane-uuid>/<sequence>`; the refs are the
/// only record. Refs under `refs/worktree/` are private to each worktree (the
/// main checkout included), so one checkout never sees another's snapshots.
public struct TurnSnapshot: Equatable, Sendable {
    public let paneID: UUID
    public let sequence: Int
    public let refName: String
    public let commit: String
    /// The repository's HEAD commit when the snapshot was taken; nil for a repo
    /// with no commits yet.
    public let head: String?
    public let createdAt: Date
    /// The turn began from idle (a session's first prompt), not from done.
    /// Snapshots written before the trailer existed read as false.
    public var isSessionStart = false

    public init(paneID: UUID, sequence: Int, refName: String, commit: String, head: String?, createdAt: Date, isSessionStart: Bool = false) {
        self.paneID = paneID
        self.sequence = sequence
        self.refName = refName
        self.commit = commit
        self.head = head
        self.createdAt = createdAt
        self.isSessionStart = isSessionStart
    }
}

/// Takes and compares turn snapshots, without touching the repository's real
/// index, HEAD, branches, or working tree. The window (`TurnSnapshotService`)
/// and cortlandd use it, each with refs of its own, so the two never race for
/// a sequence number. Every call shells out to git: call it off the main
/// thread, one at a time for a repository.
public struct TurnSnapshots: Sendable {
    public static let windowRefPrefix = "refs/worktree/cortland/turns/"
    /// The turns of workers with no pane, which cortlandd snapshots.
    public static let daemonRefPrefix = "refs/worktree/cortland/headless-turns/"
    public static let retainedCount = 50

    private let runner: ProcessRunning
    private let refPrefix: String
    /// Paths per git call, to stay under the argument length limit.
    private let batchSize: Int

    public init(runner: ProcessRunning = ProcessRunner.shared, refPrefix: String, batchSize: Int = 300) {
        self.runner = runner
        self.refPrefix = refPrefix
        self.batchSize = batchSize
    }

    /// git exited with an error.
    public struct GitFailed: LocalizedError {
        public let command: String
        public let stderr: String

        public var errorDescription: String? {
            let detail = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return detail.isEmpty ? "git \(command) failed." : "git \(command) failed: \(detail)"
        }
    }

    /// Writes the working tree (tracked changes, staged and unstaged, plus
    /// untracked files that are not ignored) to a new snapshot ref, then prunes
    /// the repository's snapshots to the newest `retainedCount`.
    public func takeSnapshot(paneID: UUID, repositoryRoot: String, isSessionStart: Bool = false) throws -> TurnSnapshot {
        let tree = try writeWorkingTree(repositoryRoot: repositoryRoot)
        let head = try currentHead(repositoryRoot: repositoryRoot)

        let sequence = (try list(repositoryRoot: repositoryRoot, paneID: paneID).map(\.sequence).max() ?? 0) + 1
        let createdAt = Date()
        let message = Self.commitMessage(
            paneID: paneID,
            sequence: sequence,
            head: head,
            createdAt: createdAt,
            isSessionStart: isSessionStart
        )

        var commitArguments = ["commit-tree", tree, "-m", message]
        if let head { commitArguments += ["-p", head] }
        let commit = try git(commitArguments, repositoryRoot: repositoryRoot, environment: Self.identityEnvironment)

        let refName = Self.refName(prefix: refPrefix, paneID: paneID, sequence: sequence)
        // The empty old value makes update-ref refuse to overwrite an existing ref.
        try git(["update-ref", refName, commit, ""], repositoryRoot: repositoryRoot)

        try prune(repositoryRoot: repositoryRoot)
        return TurnSnapshot(
            paneID: paneID,
            sequence: sequence,
            refName: refName,
            commit: commit,
            head: head,
            createdAt: Self.parseMetadata(message)?.createdAt ?? createdAt,
            isSessionStart: isSessionStart
        )
    }

    /// This checkout's snapshots, oldest first, optionally only one pane's.
    /// Within a pane that is sequence order.
    public func list(repositoryRoot: String, paneID: UUID? = nil) throws -> [TurnSnapshot] {
        let prefix = paneID.map { refPrefix + $0.uuidString.lowercased() + "/" } ?? refPrefix
        let output = try git(
            ["for-each-ref", "--format=%(refname)%1f%(objectname)%1f%(contents)%1e", prefix],
            repositoryRoot: repositoryRoot,
            trimmingOutput: false
        )
        return Self.parseSnapshotList(output, prefix: refPrefix)
    }

    /// HEAD when the snapshot `commit` was taken ("" with no commits yet), for
    /// one known only by its id. Nil when it isn't a snapshot here.
    public func headOfSnapshot(_ commit: String, repositoryRoot: String) -> String? {
        guard let text = try? git(["cat-file", "commit", commit], repositoryRoot: repositoryRoot),
              let metadata = Self.parseMetadata(text) else { return nil }
        return metadata.head ?? ""
    }

    /// Pins the patch format GitDiffText.splitDiffByFile parses regardless of
    /// user git config, and keeps a repo's external diff or textconv driver from running.
    private static let patchFlags = ["--no-color", "--no-ext-diff", "--no-textconv", "--src-prefix=a/", "--dst-prefix=b/"]
    private static let nameStatusFlags = ["--no-color", "--no-ext-diff"]

    /// Every file that differs between `commit`'s tree and the working tree
    /// now, in path order: modified and deleted files, plus files created since
    /// (untracked ones included, ignored ones not). A file left as it was when
    /// the snapshot was taken is absent, however it compares with HEAD, and a
    /// change committed since the snapshot still counts.
    ///
    /// Works in a throwaway index filled by `read-tree`, so the real index,
    /// HEAD, refs, and working tree are never touched, and no objects are
    /// written.
    public func changesSinceSnapshot(commit: String, repositoryRoot: String) throws -> [RiskChange] {
        let tempIndex = FileManager.default.temporaryDirectory
            .appendingPathComponent("cortland-turn-diff-index-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: tempIndex)
            try? FileManager.default.removeItem(atPath: tempIndex.path + ".lock")
        }
        let indexEnvironment = ["GIT_INDEX_FILE": tempIndex.path]

        try git(["read-tree", commit], repositoryRoot: repositoryRoot, environment: indexEnvironment)
        // read-tree leaves no stat data, so record it once: the diffs below
        // then skip unchanged files without rehashing each one. Exits non-zero
        // when files differ, which is the expected case.
        _ = try runGit(["update-index", "-q", "--refresh"], repositoryRoot: repositoryRoot, environment: indexEnvironment)

        let nameStatus = try git(
            ["diff"] + Self.nameStatusFlags + ["--no-renames", "--name-status"],
            repositoryRoot: repositoryRoot,
            environment: indexEnvironment,
            trimmingOutput: false
        )
        let patches = GitDiffText.splitDiffByFile(try git(
            ["diff"] + Self.patchFlags + ["--no-renames"],
            repositoryRoot: repositoryRoot,
            environment: indexEnvironment,
            trimmingOutput: false
        ))
        var changes = GitDiffText.nameStatus(nameStatus).map { entry in
            RiskChange(
                path: entry.path,
                status: entry.status == "D" ? .deleted : .modified,
                diff: patches[entry.path] ?? "No changes"
            )
        }

        let created = try git(
            ["ls-files", "-z", "--others", "--exclude-standard"],
            repositoryRoot: repositoryRoot,
            environment: indexEnvironment,
            trimmingOutput: false
        )
        for path in created.split(separator: "\0").map(String.init) {
            let diff = GitDiffText.untrackedFileDiff(relativePath: path, repositoryRoot: repositoryRoot)
            changes.append(RiskChange(path: path, status: .added, diff: diff))
        }
        return changes.sorted { $0.path < $1.path }
    }

    /// Writes the working tree (tracked changes, staged and unstaged, plus
    /// untracked files that are not ignored) to a tree object through a
    /// temporary index, and returns the tree's id.
    public func writeWorkingTree(repositoryRoot: String) throws -> String {
        let indexPath = try realIndexPath(repositoryRoot: repositoryRoot)
        let tempIndex = FileManager.default.temporaryDirectory
            .appendingPathComponent("cortland-turn-index-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: tempIndex)
            try? FileManager.default.removeItem(atPath: tempIndex.path + ".lock")
        }
        // Seeding from the real index keeps `add -A` fast: unchanged files keep
        // their cached stat data and are not rehashed. A repo that never staged
        // anything has no index yet, and git builds the temp one from scratch.
        if FileManager.default.fileExists(atPath: indexPath) {
            try FileManager.default.copyItem(atPath: indexPath, toPath: tempIndex.path)
        }
        let indexEnvironment = ["GIT_INDEX_FILE": tempIndex.path]

        // The copy keeps skip-worktree and assume-unchanged bits, and `add -A`
        // skips those entries, so the tree would hold the index version instead
        // of the local edit. Clear them in the temp index only.
        let flagged = Self.skipOrAssumeUnchangedPaths(try git(
            ["ls-files", "-v", "-z"],
            repositoryRoot: repositoryRoot,
            environment: indexEnvironment,
            trimmingOutput: false
        ))
        // update-index applies only the first of these flags per call, so each
        // runs on its own; a path without that bit is left as it is.
        let batchSize = max(self.batchSize, 1)
        for flag in ["--no-skip-worktree", "--no-assume-unchanged"] {
            for start in stride(from: 0, to: flagged.count, by: batchSize) {
                let batch = Array(flagged[start..<min(start + batchSize, flagged.count)])
                try git(["update-index", flag, "--"] + batch, repositoryRoot: repositoryRoot, environment: indexEnvironment)
            }
        }

        try git(["add", "-A"], repositoryRoot: repositoryRoot, environment: indexEnvironment)
        return try git(["write-tree"], repositoryRoot: repositoryRoot, environment: indexEnvironment)
    }

    /// HEAD's commit, or nil for a repository with no commits yet.
    public func currentHead(repositoryRoot: String) throws -> String? {
        let headResult = try runGit(["rev-parse", "--verify", "--quiet", "HEAD^{commit}"], repositoryRoot: repositoryRoot)
        let headSHA = headResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return headResult.succeeded && !headSHA.isEmpty ? headSHA : nil
    }

    /// Deletes the oldest snapshot refs beyond the newest `retainedCount`,
    /// across every pane in the repository. Internal for tests.
    func prune(repositoryRoot: String) throws {
        let snapshots = try list(repositoryRoot: repositoryRoot)
        for snapshot in Self.snapshotsToPrune(snapshots, keeping: Self.retainedCount) {
            try git(["update-ref", "-d", snapshot.refName, snapshot.commit], repositoryRoot: repositoryRoot)
        }
    }

    // MARK: - Pure helpers

    /// Paths from `git ls-files -v -z` output marked skip-worktree (`S`/`s`)
    /// or assume-unchanged (a lowercase tag).
    static func skipOrAssumeUnchangedPaths(_ lsFilesOutput: String) -> [String] {
        lsFilesOutput.split(separator: "\0").compactMap { entry in
            guard entry.count > 2, let tag = entry.first else { return nil }
            guard tag.isLowercase || tag == "S" else { return nil }
            return String(entry.dropFirst(2))
        }
    }

    public static func refName(prefix: String, paneID: UUID, sequence: Int) -> String {
        prefix + paneID.uuidString.lowercased() + "/" + String(sequence)
    }

    /// Splits `<prefix><pane-uuid>/<sequence>` into its parts.
    public static func parseRefName(_ refName: String, prefix: String) -> (paneID: UUID, sequence: Int)? {
        guard refName.hasPrefix(prefix) else { return nil }
        let parts = refName.dropFirst(prefix.count).split(separator: "/")
        guard parts.count == 2,
              let paneID = UUID(uuidString: String(parts[0])),
              let sequence = Int(parts[1]) else { return nil }
        return (paneID, sequence)
    }

    /// The commit message, with the metadata as git-style trailers.
    /// A session start adds `Cortland-Session-Start: true`; other snapshots
    /// carry no such line.
    public static func commitMessage(paneID: UUID, sequence: Int, head: String?, createdAt: Date, isSessionStart: Bool = false) -> String {
        var message = """
        Cortland turn snapshot

        Cortland-Pane: \(paneID.uuidString.lowercased())
        Cortland-Sequence: \(sequence)
        Cortland-Head: \(head ?? "none")
        Cortland-Created: \(String(format: "%.6f", createdAt.timeIntervalSince1970))
        """
        if isSessionStart {
            message += "\nCortland-Session-Start: true"
        }
        return message
    }

    public struct Metadata: Equatable, Sendable {
        public let paneID: UUID
        public let sequence: Int
        public let head: String?
        public let createdAt: Date
        public var isSessionStart = false
    }

    /// Reads the trailers `commitMessage` writes; nil when any required one is
    /// missing. The session start trailer is optional and defaults to false.
    public static func parseMetadata(_ message: String) -> Metadata? {
        var fields: [String: String] = [:]
        for line in message.split(separator: "\n") {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            fields[key] = value
        }
        guard let paneID = fields["Cortland-Pane"].flatMap(UUID.init(uuidString:)),
              let sequence = fields["Cortland-Sequence"].flatMap({ Int($0) }),
              let head = fields["Cortland-Head"],
              let created = fields["Cortland-Created"].flatMap({ Double($0) }) else { return nil }
        return Metadata(
            paneID: paneID,
            sequence: sequence,
            head: head == "none" ? nil : head,
            createdAt: Date(timeIntervalSince1970: created),
            isSessionStart: fields["Cortland-Session-Start"] == "true"
        )
    }

    /// Parses `for-each-ref` output (fields split by 0x1F, records by 0x1E)
    /// into snapshots ordered oldest first. Refs outside the snapshot layout
    /// are skipped, as are snapshot refs whose commit lacks the metadata, so
    /// one malformed ref cannot stop every later snapshot in the repo.
    public static func parseSnapshotList(_ output: String, prefix: String) -> [TurnSnapshot] {
        var snapshots: [TurnSnapshot] = []
        for record in output.split(separator: "\u{1E}") {
            let fields = record.split(separator: "\u{1F}", maxSplits: 2, omittingEmptySubsequences: false)
            guard fields.count == 3 else { continue }
            let refName = fields[0].trimmingCharacters(in: .whitespacesAndNewlines)
            guard let parsedRef = parseRefName(refName, prefix: prefix) else { continue }
            guard let metadata = parseMetadata(String(fields[2])) else { continue }
            snapshots.append(TurnSnapshot(
                paneID: parsedRef.paneID,
                sequence: parsedRef.sequence,
                refName: refName,
                commit: String(fields[1]),
                head: metadata.head,
                createdAt: metadata.createdAt,
                isSessionStart: metadata.isSessionStart
            ))
        }
        return snapshots.sorted {
            ($0.createdAt, $0.sequence) < ($1.createdAt, $1.sequence)
        }
    }

    /// The oldest snapshots beyond the newest `keeping`.
    static func snapshotsToPrune(_ snapshots: [TurnSnapshot], keeping: Int) -> [TurnSnapshot] {
        let sorted = snapshots.sorted { ($0.createdAt, $0.sequence) < ($1.createdAt, $1.sequence) }
        return Array(sorted.dropLast(keeping))
    }

    // MARK: - Git

    /// Snapshot commits carry a fixed identity so they never fail on a machine
    /// without `user.name` / `user.email` configured.
    public static let identityEnvironment = [
        "GIT_AUTHOR_NAME": "Cortland",
        "GIT_AUTHOR_EMAIL": "cortland@localhost",
        "GIT_COMMITTER_NAME": "Cortland",
        "GIT_COMMITTER_EMAIL": "cortland@localhost"
    ]

    /// The real index, resolved through git so a linked worktree's per-worktree
    /// index is found.
    private func realIndexPath(repositoryRoot: String) throws -> String {
        let path = try git(["rev-parse", "--git-path", "index"], repositoryRoot: repositoryRoot)
        return path.hasPrefix("/") ? path : URL(fileURLWithPath: repositoryRoot).appendingPathComponent(path).path
    }

    /// Runs git and returns its stdout, throwing on a non-zero exit.
    @discardableResult
    public func git(
        _ arguments: [String],
        repositoryRoot: String,
        environment: [String: String] = [:],
        trimmingOutput: Bool = true
    ) throws -> String {
        let result = try runGit(arguments, repositoryRoot: repositoryRoot, environment: environment)
        guard result.succeeded else {
            throw GitFailed(command: arguments.first ?? "", stderr: result.stderr)
        }
        return trimmingOutput ? result.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : result.stdout
    }

    /// GIT_OPTIONAL_LOCKS=0 so nothing here refreshes or locks the real index
    /// the agent is about to `git add` into. core.fsmonitor names a program git
    /// runs: never one a repository's config chose, as in GitService.
    public func runGit(
        _ arguments: [String],
        repositoryRoot: String,
        environment: [String: String] = [:]
    ) throws -> ProcessResult {
        var env = environment
        env["GIT_OPTIONAL_LOCKS"] = "0"
        return try runner.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/git"),
            arguments: ["-c", "core.fsmonitor=false", "-C", repositoryRoot] + arguments,
            currentDirectoryURL: URL(fileURLWithPath: repositoryRoot),
            environment: env
        )
    }
}
