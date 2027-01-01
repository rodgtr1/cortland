import CortlandCore
import Foundation

nonisolated struct GitStatusEntry: Equatable, Sendable {
    let path: String
    let stagedStatus: Character
    let unstagedStatus: Character
    /// The source path of a rename or copy; nil for every other entry.
    var originalPath: String? = nil

    var isUntracked: Bool {
        stagedStatus == "?" && unstagedStatus == "?"
    }

    var hasStagedChanges: Bool {
        stagedStatus != " " && stagedStatus != "?"
    }

    var hasUnstagedChanges: Bool {
        unstagedStatus != " " && unstagedStatus != "?"
    }

    /// Unmerged entry from a conflicted merge/rebase/cherry-pick:
    /// UU, AU, UA, DU, UD, AA or DD in porcelain output.
    var isConflicted: Bool {
        stagedStatus == "U" || unstagedStatus == "U"
            || (stagedStatus == "A" && unstagedStatus == "A")
            || (stagedStatus == "D" && unstagedStatus == "D")
    }
}

/// One file changed between the merge-base of HEAD and the repo's default
/// branch, from `git diff --name-status <default>...HEAD`. `status` is the
/// porcelain letter (M/A/D/R/C…); a pure value type so the git panel and tests
/// can reason over it without shelling out.
nonisolated struct GitBranchDiffEntry: Equatable, Sendable {
    let path: String
    let status: Character
}

/// One-glance dirtiness of a working tree, for the Changes panel. `conflicted`
/// counts files in a merge-conflict state; `changed` counts every other
/// modified/untracked file. `clean` means no entries at all.
nonisolated struct WorktreeStatusSummary: Equatable, Sendable {
    let changed: Int
    let conflicted: Int

    var clean: Bool { changed == 0 && conflicted == 0 }

    static let empty = WorktreeStatusSummary(changed: 0, conflicted: 0)

    /// Derives the summary from porcelain status entries: conflicted files are
    /// counted separately, everything else rolls into `changed`.
    init(entries: [GitStatusEntry]) {
        var changed = 0
        var conflicted = 0
        for entry in entries {
            if entry.isConflicted { conflicted += 1 } else { changed += 1 }
        }
        self.changed = changed
        self.conflicted = conflicted
    }

    init(changed: Int, conflicted: Int) {
        self.changed = changed
        self.conflicted = conflicted
    }
}

// Pure git porcelain over ProcessRunner — no UI state, invoked from the
// background queues that feed the git/worktree panels, so it opts out of the
// module's default main-actor isolation.
nonisolated final class GitService: Sendable {
    let runner: ProcessRunning

    init(runner: ProcessRunning = ProcessRunner.shared) {
        self.runner = runner
    }

    func repositoryRoot(from path: String) -> String? {
        WorkspaceResolver.gitRoot(from: path, runner: runner)
    }

    func currentBranch(repositoryRoot: String) throws -> String {
        let result = try runGit(
            ["symbolic-ref", "--short", "HEAD"],
            repositoryRoot: repositoryRoot,
            allowOptionalLocks: false
        )

        if result.succeeded {
            return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let detached = try runGit(
            ["rev-parse", "--short", "HEAD"],
            repositoryRoot: repositoryRoot,
            allowOptionalLocks: false
        )

        if detached.succeeded {
            return "(\(detached.stdout.trimmingCharacters(in: .whitespacesAndNewlines)))"
        }

        return "unknown"
    }

    /// Commits ahead of / behind the current branch's upstream.
    /// Returns nil when no upstream is configured (e.g. branch never pushed).
    func aheadBehindCounts(repositoryRoot: String) throws -> (ahead: Int, behind: Int)? {
        let result = try runGit(
            ["rev-list", "--left-right", "--count", "@{upstream}...HEAD"],
            repositoryRoot: repositoryRoot,
            allowOptionalLocks: false
        )

        guard result.succeeded else { return nil }

        let parts = result.stdout
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "\t")
        guard parts.count == 2,
              let behind = Int(parts[0]),
              let ahead = Int(parts[1]) else { return nil }

        return (ahead: ahead, behind: behind)
    }

    /// The repository's default branch, resolved robustly: prefer the
    /// `origin/HEAD` symbolic ref (its target with the `origin/` prefix
    /// stripped), then fall back to a local `main`, then `master` — but only
    /// when that local branch actually exists. Returns nil when none apply, so
    /// the caller can hide the "changes vs main" section rather than run a diff
    /// against a ref that isn't there.
    func defaultBranch(repositoryRoot: String) throws -> String? {
        let symbolic = try runGit(
            ["symbolic-ref", "refs/remotes/origin/HEAD", "--short"],
            repositoryRoot: repositoryRoot,
            allowOptionalLocks: false
        )
        if symbolic.succeeded {
            let ref = symbolic.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if !ref.isEmpty {
                return ref.hasPrefix("origin/") ? String(ref.dropFirst("origin/".count)) : ref
            }
        }

        for candidate in ["main", "master"] where localBranchExists(candidate, repositoryRoot: repositoryRoot) {
            return candidate
        }
        return nil
    }

    private func localBranchExists(_ branch: String, repositoryRoot: String) -> Bool {
        ((try? runGit(
            ["rev-parse", "--verify", "--quiet", "refs/heads/\(branch)"],
            repositoryRoot: repositoryRoot,
            allowOptionalLocks: false
        ))?.succeeded) ?? false
    }

    /// Files changed between the merge-base of HEAD and `defaultBranch`
    /// (`git diff --name-status <default>...HEAD`, three-dot) — the committed
    /// work an agent has done on a worktree branch, which plain `git status`
    /// can't see. Empty when there are no such changes or the diff fails.
    func changedFilesAgainstDefaultBranch(
        repositoryRoot: String,
        defaultBranch: String
    ) throws -> [GitBranchDiffEntry] {
        let result = try runGit(
            ["diff"] + Self.nameStatusFlags + ["--name-status", "\(defaultBranch)...HEAD"],
            repositoryRoot: repositoryRoot,
            allowOptionalLocks: false
        )
        guard result.succeeded else { return [] }
        return Self.parseNameStatusOutput(result.stdout)
    }

    /// Parses `git diff --name-status` output. Each line is `<status>\t<path>`,
    /// or `<status>\t<old>\t<new>` for renames/copies — where the last field is
    /// the destination path. The status letter is taken verbatim (the numeric
    /// similarity score on `R100`/`C075` is dropped).
    static func parseNameStatusOutput(_ output: String) -> [GitBranchDiffEntry] {
        GitDiffText.nameStatus(output).map { GitBranchDiffEntry(path: $0.path, status: $0.status) }
    }

    func status(repositoryRoot: String) throws -> [GitStatusEntry] {
        try statusAndFilterNote(repositoryRoot: repositoryRoot).entries
    }

    /// The status, and why a file in it may not be changed (`SandboxedGit.filterNote`).
    func statusAndFilterNote(repositoryRoot: String) throws -> (entries: [GitStatusEntry], filterNote: String) {
        // --untracked-files=all lists each untracked file individually instead
        // of collapsing a fully-untracked directory into a single "?? dir/"
        // entry, so files like .claude/skills/.../SKILL.md show up the way they
        // do in Zed. (Nested git repos such as content/15.x still come back as
        // a single "?? content/15.x/" directory entry; git won't recurse them.)
        let result = try runGit(
            Self.statusArguments(["--porcelain", "--untracked-files=all"]),
            repositoryRoot: repositoryRoot,
            allowOptionalLocks: false
        )
        // A non-zero exit (not a repository, a deleted root) must not read as
        // a clean tree; callers that want "nothing to show" catch it.
        guard result.succeeded else {
            throw WorktreeService.WorktreeError.gitFailed(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return (Self.parseStatusOutput(result.stdout), SandboxedGit.filterNote(result.stderr))
    }

    /// Whether Commit or Push skips a hook here: a sandboxed agent works in
    /// the checkout (`SandboxedGit`), and there's one git would otherwise run.
    func skipsHooks(repositoryRoot: String) -> Bool {
        guard SandboxedGit.guards(repositoryRoot) else { return false }
        return RiskScan.hasHook(on: ["pre-commit", "prepare-commit-msg", "commit-msg", "post-commit", "pre-push"],
                                root: repositoryRoot) { root, arguments in
            try? self.runGit(arguments, repositoryRoot: root, allowOptionalLocks: false)
        }
    }

    /// Dirty/clean/conflicted summary for a worktree, derived from the same
    /// porcelain status the file list uses. A worktree path is a valid
    /// repository root for `git status`, so the panel passes the checkout path
    /// straight in.
    func statusSummary(repositoryRoot: String) throws -> WorktreeStatusSummary {
        WorktreeStatusSummary(entries: try status(repositoryRoot: repositoryRoot))
    }

    /// Returns combined (staged + unstaged) diffs keyed by relative path,
    /// using two repo-wide git invocations instead of several per file.
    func diffsByPath(for entries: [GitStatusEntry], repositoryRoot: String) throws -> [String: String] {
        // The changes pane runs this on every watcher event while agents work,
        // so never take index.lock: it could fail an agent's concurrent
        // `git add`/`git commit`, and the index write re-fires the watcher.
        let stagedByPath = Self.splitDiffByFile(
            try runGit(["diff"] + Self.patchFlags + ["--cached"], repositoryRoot: repositoryRoot, allowOptionalLocks: false).stdout
        )
        let unstagedByPath = Self.splitDiffByFile(
            try runGit(["diff"] + Self.patchFlags, repositoryRoot: repositoryRoot, allowOptionalLocks: false).stdout
        )

        var combined: [String: String] = [:]
        for entry in entries {
            if entry.isUntracked {
                combined[entry.path] = (try? untrackedFileDiff(relativePath: entry.path, repositoryRoot: repositoryRoot)) ?? "No changes"
                continue
            }

            if entry.isConflicted {
                combined[entry.path] = conflictedFileDiff(relativePath: entry.path, repositoryRoot: repositoryRoot)
                continue
            }

            var output = stagedByPath[entry.path] ?? ""
            if let unstagedDiff = unstagedByPath[entry.path] {
                if !output.isEmpty {
                    output += "\n"
                }
                output += unstagedDiff
            }
            combined[entry.path] = output.isEmpty ? "No changes" : output
        }
        return combined
    }

    /// The branch's committed diff against the merge-base of HEAD and
    /// `defaultBranch` (`git diff <default>...HEAD`, three-dot), keyed by
    /// relative path, from one repo-wide invocation. A rename is keyed by its
    /// new path. Empty when the diff fails.
    func diffsAgainstDefaultBranchByPath(repositoryRoot: String, defaultBranch: String) throws -> [String: String] {
        // The changes pane runs this on every watcher event while agents work,
        // so never take index.lock (see diffsByPath).
        let result = try runGit(
            ["diff"] + Self.patchFlags + ["\(defaultBranch)...HEAD"],
            repositoryRoot: repositoryRoot,
            allowOptionalLocks: false
        )
        guard result.succeeded else { return [:] }
        return Self.splitDiffByFile(result.stdout)
    }

    /// Pins the patch format splitDiffByFile parses, whatever the user's git
    /// config says (diff.noprefix, diff.mnemonicPrefix, color.ui=always), and
    /// keeps a repo's external diff or textconv driver from running.
    private static let patchFlags = ["--no-color", "--no-ext-diff", "--no-textconv", "--src-prefix=a/", "--dst-prefix=b/"]
    /// --name-status prints no a/ b/ headers, so only color and drivers matter.
    private static let nameStatusFlags = ["--no-color", "--no-ext-diff"]

    static func splitDiffByFile(_ output: String) -> [String: String] { GitDiffText.splitDiffByFile(output) }

    static func parsePathFromDiffHeader(_ line: String) -> String? { GitDiffText.parsePathFromDiffHeader(line) }

    func stage(path: String, repositoryRoot: String) throws -> Bool {
        // `--` so a path like "-f" can't be parsed as a flag.
        try runGit(["add", "--", path], repositoryRoot: repositoryRoot).succeeded
    }

    func unstage(path: String, repositoryRoot: String) throws -> Bool {
        try runGit(unstageArguments(path: path, repositoryRoot: repositoryRoot), repositoryRoot: repositoryRoot).succeeded
    }

    /// The git command that unstages `path`, or everything when nil. A
    /// repository with no commits has no HEAD to reset to, so the paths leave
    /// the index instead; `-f` covers a file edited since it was staged, and
    /// with `--cached` the working file stays.
    func unstageArguments(path: String?, repositoryRoot: String) throws -> [String] {
        let hasHead = try runGit(["rev-parse", "--verify", "-q", "HEAD"], repositoryRoot: repositoryRoot).succeeded
        if hasHead { return ["reset", "HEAD"] + (path.map { ["--", $0] } ?? []) }
        return ["rm", "--cached", "-r", "-f", "-q", "--", path ?? "."]
    }

    func run(
        repositoryRoot: String,
        arguments: [String],
        allowOptionalLocks: Bool = true,
        timeout: TimeInterval = ProcessRunner.defaultTimeout
    ) throws -> ProcessResult {
        try runGit(arguments, repositoryRoot: repositoryRoot, allowOptionalLocks: allowOptionalLocks, timeout: timeout)
    }

    /// What git would say to refuse a `checkout` among `commands` where a
    /// sandboxed agent works (`SandboxedGit`); nil when it wouldn't.
    func refusal(of commands: [[String]], repositoryRoot: String) throws -> String? {
        guard SandboxedGit.guards(repositoryRoot) else { return nil }
        for arguments in commands where arguments.first == "checkout" {
            let result = try runGit(arguments, repositoryRoot: repositoryRoot, extra: SandboxedGit.checking(against: "HEAD"))
            if !result.succeeded { return result.stderr.trimmingCharacters(in: .whitespacesAndNewlines) }
        }
        return nil
    }

    /// `git status` that runs nothing a repository chose: a dirty submodule
    /// would be checked with its own clean filters, which anything an agent
    /// writes into the checkout could set. (`runGit` turns fsmonitor off.)
    static func statusArguments(_ flags: [String]) -> [String] {
        ["status", "--ignore-submodules=dirty"] + flags
    }

    static func parseStatusOutput(_ output: String) -> [GitStatusEntry] {
        output
            .split(separator: "\n", omittingEmptySubsequences: true)
            .compactMap { parseStatusLine(String($0)) }
    }

    static func parseStatusLine(_ line: String) -> GitStatusEntry? {
        guard line.count >= 4 else { return nil }

        let stagedStatus = line[line.startIndex]
        let unstagedStatus = line[line.index(after: line.startIndex)]
        let pathStart = line.index(line.startIndex, offsetBy: 3)
        let rawPath = String(line[pathStart...])
        let isRenameOrCopy = "RC".contains(stagedStatus) || "RC".contains(unstagedStatus)
        let destination = isRenameOrCopy ? renameDestination(in: rawPath) : rawPath
        let source = isRenameOrCopy ? renameSource(in: rawPath) : nil

        return GitStatusEntry(
            path: unquoteGitPath(destination),
            stagedStatus: stagedStatus,
            unstagedStatus: unstagedStatus,
            originalPath: source.map(unquoteGitPath)
        )
    }

    /// The destination half of a rename/copy path field, which git writes as
    /// `old -> new`. A filename may itself contain " -> ", so the separator is
    /// only searched for *outside* the C-quoted source path: git quotes any path
    /// that could be confused with its own framing (a name holding " -> " always
    /// arrives quoted, because the space alone is enough to trigger it), so once
    /// the closing quote is found, the next " -> " is the real separator.
    ///
    /// Splitting on the last " -> " instead — or splitting at all on a
    /// non-rename entry — truncates such a name at the arrow and shows a path
    /// that doesn't exist.
    static func renameDestination(in rawPath: String) -> String {
        guard let separator = renameSeparator(in: rawPath) else { return rawPath }
        return String(rawPath[separator.upperBound...])
    }

    /// The source half of a rename/copy path field, still quoted as git wrote
    /// it; nil when there is no separator.
    static func renameSource(in rawPath: String) -> String? {
        guard let separator = renameSeparator(in: rawPath) else { return nil }
        return String(rawPath[..<separator.lowerBound])
    }

    /// The real " -> " in a rename/copy path field, found as `renameDestination` describes.
    private static func renameSeparator(in rawPath: String) -> Range<String.Index>? {
        var searchStart = rawPath.startIndex
        if rawPath.hasPrefix("\""), let closingQuote = closingQuoteIndex(in: rawPath) {
            searchStart = rawPath.index(after: closingQuote)
        }
        return rawPath.range(of: " -> ", range: searchStart..<rawPath.endIndex)
    }

    /// Index of the quote that closes a C-quoted path, skipping `\"` escapes.
    private static func closingQuoteIndex(in raw: String) -> String.Index? {
        var i = raw.index(after: raw.startIndex)
        while i < raw.endIndex {
            if raw[i] == "\\" {
                i = raw.index(i, offsetBy: 2, limitedBy: raw.endIndex) ?? raw.endIndex
                continue
            }
            if raw[i] == "\"" { return i }
            i = raw.index(after: i)
        }
        return nil
    }

    static func unquoteGitPath(_ raw: String) -> String { GitDiffText.unquoteGitPath(raw) }

    private func runGit(
        _ arguments: [String],
        repositoryRoot: String,
        allowOptionalLocks: Bool = true,
        timeout: TimeInterval = ProcessRunner.defaultTimeout,
        extra: [String: String] = [:]
    ) throws -> ProcessResult {
        var environment = ProcessInfo.processInfo.environment.merging(extra) { $1 }
        if !allowOptionalLocks {
            environment["GIT_OPTIONAL_LOCKS"] = "0"
        }

        return try runner.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/git"),
            // core.fsmonitor names a program git runs: never one a
            // repository's config (anything an agent writes) chose.
            arguments: ["-c", "core.fsmonitor=false", "-C", repositoryRoot] + arguments,
            currentDirectoryURL: URL(fileURLWithPath: repositoryRoot),
            environment: environment,
            timeout: timeout
        )
    }

    /// Unmerged paths can't be diffed against the index (`git diff --cached`
    /// prints "* Unmerged path" and `git diff` emits combined-diff format),
    /// so show the working-tree contents, which carry the <<<<<<< / =======
    /// / >>>>>>> conflict markers the user needs to resolve.
    private func conflictedFileDiff(relativePath: String, repositoryRoot: String) -> String {
        let filePath = URL(fileURLWithPath: repositoryRoot).appendingPathComponent(relativePath).path
        guard FileManager.default.fileExists(atPath: filePath) else {
            return "Conflicted: file not present in working tree"
        }
        guard let content = GitDiffText.readableTextForDiff(atPath: filePath) else {
            return "Conflicted: file too large or binary to preview"
        }
        return Self.conflictMarkerDiff(relativePath: relativePath, content: content)
    }

    static func conflictMarkerDiff(relativePath: String, content: String, contextLines: Int = 3) -> String {
        var lines = content.components(separatedBy: .newlines)
        if lines.last == "" {
            lines.removeLast()
        }

        var diffOutput = "diff --git a/\(relativePath) b/\(relativePath)\n"
        diffOutput += "conflict\n"
        diffOutput += "--- a/\(relativePath)\n"
        diffOutput += "+++ b/\(relativePath)\n"

        // Only emit the regions around conflict markers (plus a few context
        // lines) instead of the whole file, so a conflict deep in a large file
        // isn't pushed past the diff view's height cap and hidden.
        let markerIndices = lines.indices.filter { index in
            let line = lines[index]
            return line.hasPrefix("<<<<<<<") || line.hasPrefix("|||||||")
                || line.hasPrefix("=======") || line.hasPrefix(">>>>>>>")
        }

        guard !markerIndices.isEmpty else {
            diffOutput += "@@ -1,\(lines.count) +1,\(lines.count) @@\n"
            for line in lines {
                diffOutput += " \(line)\n"
            }
            return diffOutput
        }

        var regions: [(start: Int, end: Int)] = []
        for index in markerIndices {
            let start = max(0, index - contextLines)
            let end = min(lines.count - 1, index + contextLines)
            if let last = regions.last, start <= last.end + 1 {
                regions[regions.count - 1].end = max(last.end, end)
            } else {
                regions.append((start, end))
            }
        }

        for region in regions {
            let count = region.end - region.start + 1
            diffOutput += "@@ -\(region.start + 1),\(count) +\(region.start + 1),\(count) @@\n"
            for index in region.start...region.end {
                diffOutput += " \(lines[index])\n"
            }
        }
        return diffOutput
    }

    func untrackedFileDiff(relativePath: String, repositoryRoot: String) throws -> String {
        GitDiffText.untrackedFileDiff(relativePath: relativePath, repositoryRoot: repositoryRoot)
    }
}
