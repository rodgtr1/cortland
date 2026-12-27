import CortlandCore
import Foundation

/// GitHub pull requests through the GitHub CLI (`gh`): gh owns the login and
/// the token, Cortland only runs it (always with the worktree root as its
/// directory, so the branch gh sees is the pane's) and reads its --json
/// output. Ported from the Linux app's src/github.{h,cpp}.
///
/// The static functions are pure parsing and prompt building, testable
/// without gh; `Client` runs gh and git and blocks, so it is called off the
/// main thread.
nonisolated enum GitHubPR {
    /// What a check's result means for the summary counts.
    enum CheckState: String, Sendable { case passed, failed, pending, skipped }

    struct Check: Equatable, Sendable {
        /// A CheckRun's name or a StatusContext's context.
        var name = ""
        /// A CheckRun's workflowName; empty for a status.
        var workflow = ""
        var state: CheckState = .pending
        /// detailsUrl / targetUrl.
        var url = ""
        /// The GitHub Actions run id from the url, 0 when none.
        var runId: Int64 = 0
        var startedAt: Date?
    }

    struct PullRequest: Equatable, Sendable {
        var number = 0
        var url = ""
        /// OPEN, MERGED, CLOSED.
        var state = ""
        var draft = false
        var title = ""
        var base = ""
        var head = ""
        /// APPROVED, CHANGES_REQUESTED, REVIEW_REQUIRED, or empty.
        var reviewDecision = ""
        var checks: [Check] = []

        func count(_ s: CheckState) -> Int { checks.filter { $0.state == s }.count }

        /// "open", "draft", "merged" or "closed".
        var displayState: String {
            if state == "MERGED" { return "merged" }
            if state == "CLOSED" { return "closed" }
            return draft ? "draft" : "open"
        }

        /// Checks and the send buttons only matter while the PR can still change.
        var isOpen: Bool { displayState == "open" || displayState == "draft" }
    }

    struct RepoInfo: Equatable, Sendable {
        var url = ""
        var nameWithOwner = ""
        var defaultBranch = ""
    }

    struct Review: Equatable, Sendable {
        var author: String
        /// APPROVED, CHANGES_REQUESTED, COMMENTED, ...
        var state: String
        var body: String
    }

    struct Comment: Equatable, Sendable {
        var author: String
        var body: String
    }

    struct InlineComment: Equatable, Sendable {
        var author: String
        var path: String
        var line: Int
        /// `line` is null: the code moved, original_line is shown.
        var outdated: Bool
        var body: String
    }

    struct FailedLog: Equatable, Sendable {
        var checkName: String
        var runId: Int64
        /// gh run view --log-failed, already trimmed.
        var log: String
    }

    // MARK: - Parsing

    private static func object(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func string(_ o: [String: Any], _ key: String) -> String {
        o[key] as? String ?? ""
    }

    private static func login(_ v: Any?) -> String {
        (v as? [String: Any])?["login"] as? String ?? ""
    }

    private static func date(_ s: String) -> Date? {
        if s.isEmpty { return nil }
        let plain = ISO8601DateFormatter()
        if let d = plain.date(from: s) { return d }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: s)
    }

    /// A CheckRun (status + conclusion), mapped as `gh pr checks` does.
    static func checkRunState(status: String, conclusion: String) -> CheckState {
        guard status.uppercased() == "COMPLETED" else { return .pending }
        switch conclusion.uppercased() {
        case "SUCCESS": return .passed
        case "SKIPPED", "NEUTRAL", "STALE": return .skipped
        case "FAILURE", "CANCELLED", "TIMED_OUT", "ACTION_REQUIRED", "STARTUP_FAILURE", "ERROR": return .failed
        default: return .pending
        }
    }

    /// A StatusContext (state).
    static func statusContextState(_ state: String) -> CheckState {
        switch state.uppercased() {
        case "SUCCESS": return .passed
        case "FAILURE", "ERROR": return .failed
        default: return .pending  // PENDING, EXPECTED
        }
    }

    /// The Actions run id in a check's detailsUrl
    /// (https://github.com/o/r/actions/runs/<id>/job/<job>), 0 when there is none.
    static func runId(fromURL url: String) -> Int64 {
        guard let range = url.range(of: "/actions/runs/") else { return 0 }
        let digits = url[range.upperBound...].prefix { $0.isASCII && $0.isNumber }
        return Int64(digits) ?? 0
    }

    /// `gh pr view --json number,url,state,isDraft,title,baseRefName,
    /// headRefName,reviewDecision,statusCheckRollup`. Re-runs of one check
    /// keep only the latest. nil for anything that is not that object.
    static func parsePullRequest(_ json: Data) -> PullRequest? {
        guard let o = object(json), let number = o["number"] as? Int else { return nil }
        var pr = PullRequest()
        pr.number = number
        pr.url = string(o, "url")
        pr.state = string(o, "state").uppercased()
        pr.draft = o["isDraft"] as? Bool ?? false
        pr.title = string(o, "title")
        pr.base = string(o, "baseRefName")
        pr.head = string(o, "headRefName")
        pr.reviewDecision = string(o, "reviewDecision")
        // Re-runs leave several entries with one name; the latest one counts.
        var byKey: [String: Int] = [:]
        for case let e as [String: Any] in (o["statusCheckRollup"] as? [Any] ?? []) {
            var c = Check()
            if string(e, "__typename") == "StatusContext" || e["context"] != nil {
                c.name = string(e, "context")
                c.state = statusContextState(string(e, "state"))
                c.url = string(e, "targetUrl")
            } else {
                c.name = string(e, "name")
                c.workflow = string(e, "workflowName")
                c.state = checkRunState(status: string(e, "status"), conclusion: string(e, "conclusion"))
                c.url = string(e, "detailsUrl")
            }
            c.startedAt = date(string(e, "startedAt"))
            c.runId = runId(fromURL: c.url)
            let key = c.workflow + "\n" + c.name
            if let i = byKey[key] {
                let old = pr.checks[i].startedAt
                if old == nil || (c.startedAt.map { $0 >= old! } ?? false) { pr.checks[i] = c }
            } else {
                byKey[key] = pr.checks.count
                pr.checks.append(c)
            }
        }
        return pr
    }

    /// `gh repo view --json url,nameWithOwner,defaultBranchRef`.
    static func parseRepoInfo(_ json: Data) -> RepoInfo? {
        guard let o = object(json), o["url"] != nil else { return nil }
        return RepoInfo(
            url: string(o, "url"),
            nameWithOwner: string(o, "nameWithOwner"),
            defaultBranch: (o["defaultBranchRef"] as? [String: Any]).map { string($0, "name") } ?? ""
        )
    }

    /// `gh pr view --json reviews,comments`.
    static func parseReviews(_ json: Data) -> [Review] {
        (object(json)?["reviews"] as? [Any] ?? []).compactMap { v in
            guard let r = v as? [String: Any] else { return nil }
            return Review(author: login(r["author"]), state: string(r, "state"), body: string(r, "body"))
        }
    }

    static func parseComments(_ json: Data) -> [Comment] {
        (object(json)?["comments"] as? [Any] ?? []).compactMap { v in
            guard let c = v as? [String: Any] else { return nil }
            return Comment(author: login(c["author"]), body: string(c, "body"))
        }
    }

    /// `gh api repos/{owner}/{repo}/pulls/N/comments`.
    static func parseInlineComments(_ json: Data) -> [InlineComment] {
        guard let array = (try? JSONSerialization.jsonObject(with: json)) as? [Any] else { return [] }
        return array.compactMap { v in
            guard let c = v as? [String: Any] else { return nil }
            let line = c["line"] as? Int
            return InlineComment(
                author: login(c["user"]),
                path: string(c, "path"),
                line: line ?? (c["original_line"] as? Int ?? 0),
                outdated: line == nil,
                body: string(c, "body")
            )
        }
    }

    /// The PR url `gh pr create` prints (its last https:// line), or empty.
    static func url(fromCreateOutput output: String) -> String {
        for line in output.split(separator: "\n", omittingEmptySubsequences: false).reversed() {
            let l = line.trimmingCharacters(in: .whitespaces)
            if l.hasPrefix("https://") || l.hasPrefix("http://") { return l }
        }
        return ""
    }

    /// Whether `gh pr view` failed only because the branch has no PR.
    static func isNoPullRequest(_ stderr: String) -> Bool {
        stderr.range(of: "no pull requests found", options: .caseInsensitive) != nil
    }

    /// Whether gh failed because it is not logged in.
    static func isAuthFailure(_ stderr: String) -> Bool {
        stderr.contains("gh auth login")
            || stderr.range(of: "not logged in", options: .caseInsensitive) != nil
            || stderr.range(of: "authentication required", options: .caseInsensitive) != nil
    }

    /// The last `maxLines` lines of `gh run view --log-failed` output,
    /// readable: ANSI colour and per-line timestamps stripped, the job/step
    /// columns turned into a "[job / step]" header where they change.
    static func tidyFailedLog(_ log: String, maxLines: Int) -> String {
        let ansi = try! NSRegularExpression(pattern: "\u{1b}\\[[0-9;]*[A-Za-z]")
        let stamp = try! NSRegularExpression(pattern: "^\u{FEFF}?\\d{4}-\\d\\d-\\d\\dT[0-9:.]+Z ?")
        func strip(_ re: NSRegularExpression, _ s: String) -> String {
            re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "")
        }
        var out: [String] = []
        var lastHeader = ""
        for raw in log.split(separator: "\n", omittingEmptySubsequences: false) {
            var line = String(raw)
            if line.hasSuffix("\r") { line.removeLast() }
            line = strip(ansi, line)
            // `job<TAB>step<TAB>timestamp text`
            let cols = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            var text = line
            if cols.count >= 3 {
                let header = "[\(cols[0]) / \(cols[1])]"
                if header != lastHeader {
                    out.append(header)
                    lastHeader = header
                }
                text = cols[2...].joined(separator: "\t")
            }
            out.append(strip(stamp, text))
        }
        while let last = out.last, last.trimmingCharacters(in: .whitespaces).isEmpty { out.removeLast() }
        if maxLines > 0 && out.count > maxLines { out = Array(out.suffix(maxLines)) }
        return out.joined(separator: "\n")
    }

    // MARK: - Prompts

    private static func quoted(_ body: String) -> String {
        body.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                var l = String(line)
                if l.hasSuffix("\r") { l.removeLast() }
                return "  " + l
            }
            .joined(separator: "\n")
    }

    static func checkLabel(_ c: Check) -> String {
        c.workflow.isEmpty || c.workflow == c.name ? c.name : "\(c.name) (\(c.workflow))"
    }

    private static func isBlank(_ s: String) -> Bool {
        s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Asks the agent to fix the failed checks: each failed check with its
    /// link, then the logs' tails.
    static func failurePrompt(_ pr: PullRequest, logs: [FailedLog]) -> String {
        var p = ["CI checks failed on pull request #\(pr.number) \"\(pr.title)\" (\(pr.url)).", "", "Failed checks:"]
        for c in pr.checks where c.state == .failed {
            p.append(c.url.isEmpty ? "- \(checkLabel(c))" : "- \(checkLabel(c)): \(c.url)")
        }
        for l in logs where !isBlank(l.log) {
            p += ["", "Log of the failed steps, \(l.checkName) (run \(l.runId)), last lines:", "```", l.log, "```"]
        }
        p += ["", "Find the cause of these failures and fix it. `gh run view <run-id> --log-failed` shows the full logs."]
        return p.joined(separator: "\n")
    }

    /// Asks the agent to address the PR's review feedback. Empty when there is none.
    static func reviewPrompt(_ pr: PullRequest, reviews: [Review], comments: [Comment], inline: [InlineComment]) -> String {
        var body: [String] = []
        var rs: [String] = []
        for r in reviews {
            if isBlank(r.body) && r.state != "CHANGES_REQUESTED" { continue }
            let state = r.state.lowercased().replacingOccurrences(of: "_", with: " ")
            rs.append("- \(r.author) (\(state))\(isBlank(r.body) ? "" : ":")")
            if !isBlank(r.body) { rs.append(quoted(r.body)) }
        }
        if !rs.isEmpty { body += ["", "Reviews:"] + rs }
        var ins: [String] = []
        // Stable: by path, then line.
        let sorted = inline.enumerated().sorted { a, b in
            if a.element.path != b.element.path { return a.element.path < b.element.path }
            if a.element.line != b.element.line { return a.element.line < b.element.line }
            return a.offset < b.offset
        }.map(\.element)
        for c in sorted where !isBlank(c.body) {
            let place = c.line > 0 ? "\(c.path):\(c.line)" : c.path
            ins.append("- \(place) (\(c.author)\(c.outdated ? ", outdated" : "")):")
            ins.append(quoted(c.body))
        }
        if !ins.isEmpty { body += ["", "Inline comments:"] + ins }
        var cs: [String] = []
        for c in comments where !isBlank(c.body) {
            cs += ["- \(c.author):", quoted(c.body)]
        }
        if !cs.isEmpty { body += ["", "Conversation:"] + cs }
        if body.isEmpty { return "" }
        var p = ["Review feedback on pull request #\(pr.number) \"\(pr.title)\" (\(pr.url))."]
        p += body
        p += ["", "Address this feedback in the code."]
        return p.joined(separator: "\n")
    }

    /// The pane to hand a prompt to: the focused pane when it runs an agent
    /// in `root`, else the first agent pane in `root`; nil for none.
    static func pickAgentPane(_ panes: [ChangesComments.AgentPane], root: String, focused: UUID?) -> ChangesComments.Agent? {
        let agents = ChangesComments.candidates(panes, repositoryPath: root)
        return agents.first { $0.id == focused } ?? agents.first
    }

    /// The PR draft the Open PR dialog starts from: one commit gives its
    /// subject and no body; several give the last subject and a bullet list
    /// of all of them; none gives the branch name.
    struct Draft: Equatable, Sendable {
        var title: String
        var body: String
    }

    static func draft(subjectsOldestFirst subjects: [String], branch: String) -> Draft {
        if subjects.isEmpty { return Draft(title: branch, body: "") }
        if subjects.count == 1 { return Draft(title: subjects[0], body: "") }
        return Draft(title: subjects.last!, body: subjects.map { "- " + $0 }.joined(separator: "\n"))
    }

    // MARK: - Running gh

    enum Availability: Sendable { case unknown, missing, unauthenticated, ready }

    /// One refresh: the repository's GitHub info (unless already known) and
    /// the branch's pull request.
    struct Snapshot: Equatable, Sendable {
        var availability: Availability = .unknown
        var isGitHub = false
        var repo: RepoInfo?
        /// nil: no PR for the branch (or an error).
        var pr: PullRequest?
        /// A failure worth a line in the panel.
        var error = ""
    }

    struct CreateResult: Equatable, Sendable {
        var url = ""
        var error = ""
    }

    static let logTailLines = 150
    static let defaultTimeout: TimeInterval = 60
    static let prViewFields = "number,url,state,isDraft,title,baseRefName,headRefName,reviewDecision,statusCheckRollup"

    /// Runs gh (and git, for push and the draft). Blocking.
    struct Client: Sendable {
        var runner: ProcessRunning = ProcessRunner.shared
        /// Where gh is, looked up on each call so an install or uninstall
        /// since the last refresh is noticed. nil: not installed.
        var ghPath: @Sendable () -> String? = { Client.findGh() }
        /// PATH for gh: it runs git (and credential helpers) itself.
        var searchPath: @Sendable () -> String = { DocumentFormatter.shellSearchPath }
        var gitTimeout: TimeInterval = 30 * 60

        /// gh on the login shell's PATH (an app started from Finder has a
        /// bare PATH without Homebrew).
        static func findGh() -> String? {
            var dirs = DocumentFormatter.shellSearchPath.split(separator: ":").map(String.init)
            dirs += ["/opt/homebrew/bin", "/usr/local/bin"]
            return dirs.map { $0 + "/gh" }.first { FileManager.default.isExecutableFile(atPath: $0) }
        }

        var installed: Bool { ghPath() != nil }

        /// `gh <args>` in `root` without prompts, colour, pager or update
        /// notices. nil when gh is missing or couldn't be started.
        func gh(_ root: String?, _ args: [String], timeout: TimeInterval = GitHubPR.defaultTimeout) -> ProcessResult? {
            guard let path = ghPath() else { return nil }
            var env = [
                "PATH": searchPath(),
                "GH_PROMPT_DISABLED": "1",
                "GH_NO_UPDATE_NOTIFIER": "1",
                "GH_SPINNER_DISABLED": "1",
                "NO_COLOR": "1",
                "GH_PAGER": "cat",
            ]
            let dir = root.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
            if let dir { env = SandboxedGit.environment(env, directory: dir.path) }
            return try? runner.run(
                executableURL: URL(fileURLWithPath: path),
                arguments: args,
                currentDirectoryURL: dir,
                environment: env,
                timeout: timeout
            )
        }

        private func git(_ root: String, _ args: [String], timeout: TimeInterval = ProcessRunner.defaultTimeout) -> ProcessResult? {
            try? GitService(runner: runner).run(repositoryRoot: root, arguments: args, timeout: timeout)
        }

        func checkAvailability() -> Availability {
            guard installed else { return .missing }
            return gh(nil, ["auth", "status"], timeout: 30)?.succeeded == true ? .ready : .unauthenticated
        }

        private static func failureText(_ what: String, _ r: ProcessResult?) -> String {
            guard let r else { return "\(what): gh could not be run." }
            let err = r.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return err.isEmpty ? "\(what) failed." : "\(what) failed: \(err)"
        }

        func fetch(root: String, known: Availability, knownRepo: RepoInfo?) -> Snapshot {
            var s = Snapshot()
            guard installed else {
                s.availability = .missing
                return s
            }
            s.availability = known == .unknown ? checkAvailability() : known
            guard s.availability == .ready else { return s }
            s.repo = knownRepo
            if s.repo == nil {
                let r = gh(root, ["repo", "view", "--json", "url,nameWithOwner,defaultBranchRef"])
                if let r, r.succeeded { s.repo = GitHubPR.parseRepoInfo(Data(r.stdout.utf8)) }
                if s.repo == nil {
                    // gh answers every command this way once its token is revoked.
                    if let r, GitHubPR.isAuthFailure(r.stderr) { s.availability = .unauthenticated }
                    return s  // not a GitHub repository (or no remote)
                }
            }
            s.isGitHub = true
            let r = gh(root, ["pr", "view", "--json", GitHubPR.prViewFields])
            if let r, r.succeeded {
                s.pr = GitHubPR.parsePullRequest(Data(r.stdout.utf8))
                if s.pr == nil { s.error = "gh pr view gave output Cortland could not read." }
            } else if let r, GitHubPR.isAuthFailure(r.stderr) {
                s.availability = .unauthenticated
            } else if !(r.map { GitHubPR.isNoPullRequest($0.stderr) } ?? false) {
                s.error = Self.failureText("gh pr view", r)
            }
            return s
        }

        /// Pushes the branch first when it isn't on a remote yet or has
        /// unpushed commits, then `gh pr create`.
        func createPullRequest(root: String, base: String, title: String, body: String, draft: Bool) -> CreateResult {
            var out = CreateResult()
            let symbolic = git(root, ["symbolic-ref", "--short", "HEAD"], timeout: 30)
            guard let symbolic, symbolic.succeeded else {
                out.error = "Check out a branch before opening a pull request."
                return out
            }
            func trimmed(_ r: ProcessResult?) -> String {
                (r?.stdout ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            }
            let branch = trimmed(symbolic)
            let into = base.isEmpty
                ? ((try? GitService(runner: runner).defaultBranch(repositoryRoot: root)) ?? nil) ?? ""
                : base
            guard branch != into else {
                out.error = "Make a branch first: a pull request can't go from \(into) into itself."
                return out
            }
            // Where the branch is pushed: to the branch it tracks on a remote,
            // or else to one of its own name on origin. Tracking the base (as
            // after `git checkout -b fix origin/main`) only says where it
            // started: pushing there would put the commits on the base itself.
            let tracks = git(root, ["rev-parse", "--verify", "--quiet", "@{upstream}"], timeout: 30)?.succeeded == true
            func branchConfig(_ key: String) -> String {
                tracks ? trimmed(git(root, ["config", "--get", "branch.\(branch).\(key)"], timeout: 30)) : ""
            }
            let refs = "refs/heads/"
            let trackedRemote = branchConfig("remote")
            let merge = branchConfig("merge")
            let tracked = merge.hasPrefix(refs) ? String(merge.dropFirst(refs.count)) : ""
            let own = !trackedRemote.isEmpty && trackedRemote != "." && !tracked.isEmpty && tracked != into
            let head = own ? tracked : branch
            let ahead = own ? Int(trimmed(git(root, ["rev-list", "--count", "@{upstream}..HEAD"], timeout: 30))) ?? 0 : 0
            if !own || ahead > 0 {
                // Both ends named, so the user's push.default can't send it elsewhere.
                let push = ["push"] + (own ? [trackedRemote] : ["-u", "origin"]) + ["HEAD:" + refs + head]
                let r = git(root, push, timeout: gitTimeout)
                guard r?.succeeded == true else {
                    let err = (r?.stderr ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    out.error = err.isEmpty ? "git push failed." : "git push failed: \(err)"
                    return out
                }
            }
            var args = ["pr", "create", "--head", head, "--title", title, "--body", body]
            if !base.isEmpty { args += ["--base", base] }
            if draft { args.append("--draft") }
            let r = gh(root, args, timeout: 120)
            guard let r, r.succeeded else {
                out.error = Self.failureText("gh pr create", r)
                return out
            }
            out.url = GitHubPR.url(fromCreateOutput: r.stdout)
            return out
        }

        /// The Open PR dialog's title and body from the commits since `base`.
        func draftFor(root: String, base: String, branch: String) -> Draft {
            var subjects: [String] = []
            if !base.isEmpty {
                for ref in ["origin/" + base, base] {
                    guard let r = git(root, ["log", "--no-color", "--format=%s", "--reverse", ref + "..HEAD", "--"]),
                          r.succeeded else { continue }
                    subjects = r.stdout.split(separator: "\n")
                        .map { $0.trimmingCharacters(in: .whitespaces) }
                        .filter { !$0.isEmpty }
                    return GitHubPR.draft(subjectsOldestFirst: subjects, branch: branch)
                }
            }
            // No base to compare with: the last commit alone.
            if let r = git(root, ["log", "-1", "--no-color", "--format=%s"]), r.succeeded {
                let s = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                if !s.isEmpty { subjects.append(s) }
            }
            return GitHubPR.draft(subjectsOldestFirst: subjects, branch: branch)
        }

        /// The failure prompt, with the tail of each failed run's log.
        func fetchFailurePrompt(root: String, pr: PullRequest) -> String {
            var runs: [(Int64, String)] = []
            var seen = Set<Int64>()
            for c in pr.checks where c.state == .failed && c.runId != 0 && !seen.contains(c.runId) {
                seen.insert(c.runId)
                runs.append((c.runId, GitHubPR.checkLabel(c)))
            }
            // The budget is shared, so one noisy run cannot crowd out the others.
            let each = runs.isEmpty ? 0 : max(20, GitHubPR.logTailLines / runs.count)
            var logs: [FailedLog] = []
            for (id, name) in runs {
                guard let r = gh(root, ["run", "view", String(id), "--log-failed"], timeout: 120), r.succeeded else { continue }
                logs.append(FailedLog(checkName: name, runId: id, log: GitHubPR.tidyFailedLog(r.stdout, maxLines: each)))
            }
            return GitHubPR.failurePrompt(pr, logs: logs)
        }

        /// The review prompt (empty when there's no feedback), or an error.
        func fetchReviewPrompt(root: String, pr: PullRequest) -> (prompt: String, error: String) {
            let n = String(pr.number)
            let top = gh(root, ["pr", "view", n, "--json", "reviews,comments"])
            guard let top, top.succeeded else { return ("", Self.failureText("gh pr view", top)) }
            // gh fills {owner}/{repo} from the repository it runs in.
            let inl = gh(root, ["api", "repos/{owner}/{repo}/pulls/\(n)/comments?per_page=100"])
            guard let inl, inl.succeeded else { return ("", Self.failureText("gh api", inl)) }
            let topData = Data(top.stdout.utf8)
            return (GitHubPR.reviewPrompt(
                pr,
                reviews: GitHubPR.parseReviews(topData),
                comments: GitHubPR.parseComments(topData),
                inline: GitHubPR.parseInlineComments(Data(inl.stdout.utf8))
            ), "")
        }
    }
}
