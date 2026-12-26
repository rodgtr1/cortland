import CortlandCore
import CortlandDaemonProtocol
import Foundation

// queue_add with fix_of (docs/queue.md in the Linux repository, "Before a fix
// item is added"), ported from the Linux cortlandd's
// tools/daemon/daemonqueue_followup.cpp: what git and the queue already have
// of the finding, then the item. Read-only until it's added: nothing here
// fetches, merges or moves a branch, and nothing drops an item or marks one
// ready. The comparison is Queue.checkFollowUp (QueueFollowUp.swift).
extension DaemonServer {
    /// What makes a queue_add a fix item's, compared first (queueAddFix).
    static let queueFixKeys = ["fix_of", "tests", "distinct", "uncertain", "check"]

    private static let followUpAskOriginMs = 8000  // to ask origin where its default branch is
    private static let followUpSearchMs = 15000  // for all the searches of the default branch's history
    private static let followUpMaxAccepted = 24  // accepted items looked for in git

    /// The branch the finder is on: its item's (a worker's or its reviewer's),
    /// else the last one started in the stack of what it's a fix of, else that
    /// item's own.
    static func queueFinderBranch(_ items: [QueueItem], fromItem: String, fixOf: String) -> String {
        let from = items.first { $0.id == fromItem }
        if let from, !from.branch.isEmpty { return from.branch }
        guard let owner = items.first(where: { $0.id == fixOf }) else { return "" }
        var branch = owner.branch, started = owner.started
        if !owner.stack.isEmpty {
            for it in items where it.stack == owner.stack && it.state != .dropped && !it.branch.isEmpty && it.started > started {
                branch = it.branch
                started = it.started
            }
        }
        return branch
    }

    /// Runs `steps` one after the other, each calling its continuation; then `done`.
    private func queueInTurn(_ steps: [(@escaping () -> Void) -> Void], then done: @escaping () -> Void) {
        guard let first = steps.first else { return done() }
        first { [weak self] in self?.queueInTurn(Array(steps.dropFirst()), then: done) }
    }

    /// What the default branch and the queue have of the finding. `ask`: ask
    /// origin whether its default branch has moved past the copy here.
    func queueFollowUpFacts(_ root: String, finding: QueueFollowUp, ask: Bool,
                            done: @escaping (QueueFollowUpFacts) -> Void) {
        let items = Queue.loadItems(Queue.queueDir(root))
        let given = finding.tests.isEmpty ? Queue.testsIn(finding.spec) : finding.tests
        let tests = Array(given.prefix(Queue.followUpTests))
        let allFiles = Queue.sourcesIn(finding.spec)
        let files = Array(allFiles.prefix(Queue.followUpTests))
        let over = Array(given.dropFirst(tests.count)) + Array(allFiles.dropFirst(files.count))
        var f = QueueFollowUpFacts()
        // 0 yes, 1 no, else couldn't tell.
        let contains: (String, String, @escaping (Int32) -> Void) -> Void = { [weak self] a, b, then in
            self?.runGitAsync(arguments: ["merge-base", "--is-ancestor", a, b], currentDirectory: root) { then($0.terminationStatus) }
        }
        queueGitFacts(root) { [weak self] g in
            guard let self else { return }
            // The default branch as far as this repository knows: origin's
            // copy, unless the local one has all of that and more.
            let def = g.defaultBranch
            let local = g.tips[def] ?? ""
            var origin = "", useLocal = true, head = ""
            var steps: [(@escaping () -> Void) -> Void] = []
            steps.append { next in
                self.runGitAsync(arguments: ["rev-parse", "--verify", "--quiet", "refs/remotes/origin/\(def)^{commit}"],
                                 currentDirectory: root) { r in
                    origin = r.succeeded ? r.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : ""
                    next()
                }
            }
            steps.append { next in
                guard !origin.isEmpty, !local.isEmpty else {
                    useLocal = origin.isEmpty
                    return next()
                }
                contains(origin, local) { code in
                    useLocal = code == 0
                    next()
                }
            }
            steps.append { next in
                f.target = useLocal ? def : "origin/" + def
                f.targetCommit = useLocal ? local : origin
                if f.targetCommit.isEmpty { f.unchecked.append("the default branch (no commit of \(def) here)") }
                if !over.isEmpty {
                    f.unchecked.append("\(f.target)'s history for \(over.joined(separator: ", ")) (too many at once)")
                }
                guard ask, !origin.isEmpty else { return next() }
                self.runGitAsync(arguments: ["ls-remote", "origin", "refs/heads/\(def)"], currentDirectory: root,
                                 timeoutMs: Self.followUpAskOriginMs) { r in
                    let there = String(r.stdout.split(separator: "\t", maxSplits: 1).first ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !r.succeeded || there.isEmpty {
                        let err = r.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                            .split(separator: "\n").last.map(String.init) ?? (r.timedOut ? "it didn't answer in time" : "")
                        f.unchecked.append("whether origin's \(def) has moved since it was last fetched ("
                            + "\(r.succeeded ? "it has no such branch" : err))")
                        return next()
                    }
                    contains(there, f.targetCommit) { code in
                        if code != 0 {
                            f.unchecked.append("what origin's \(def) has gained since it was last fetched: it's at "
                                + "\(there.prefix(9)), the copy here at \(f.targetCommit.prefix(9))")
                        }
                        next()
                    }
                }
            }
            steps.append { next in
                f.branch = Self.queueFinderBranch(items, fromItem: finding.fromItem, fixOf: finding.fixOf)
                head = f.branch.isEmpty ? "" : g.tips[f.branch] ?? ""
                if head.isEmpty { f.unchecked.append("which fixes the branch it was found on has (no such branch here yet)") }
                next()
            }
            // Where each accepted item's work that may be about this is: on the
            // finder's branch, on the default branch, or on neither.
            var looked = 0
            for it in items where it.state == .done {
                let theirs = Queue.testsOf(it)
                let about = it.id == finding.fixOf || given.contains { t in theirs.contains { Queue.sameTest(t, $0) } }
                if !about { continue }
                looked += 1
                if looked > Self.followUpMaxAccepted { break }
                steps.append { next in
                    let commit = it.acceptedCommit.isEmpty ? g.tips[it.branch] ?? "" : it.acceptedCommit
                    if commit.isEmpty { return next() }
                    let onTarget: (Int32) -> Void = { here in
                        guard here != 0, !f.targetCommit.isEmpty else {
                            if here == 0 { f.fixedIn[it.id] = .branch }
                            return next()
                        }
                        contains(commit, f.targetCommit) { inTarget in
                            if inTarget == 0 {
                                f.fixedIn[it.id] = .target
                            } else if here == 1 {
                                f.fixedIn[it.id] = .elsewhere
                            }
                            next()
                        }
                    }
                    if head.isEmpty { return onTarget(-1) }
                    contains(commit, head, onTarget)
                }
            }
            self.queueInTurn(steps) { [weak self] in
                guard let self else { return }
                // Commits the default branch has and the finder's branch doesn't,
                // that name one of the tests or change a source file the spec names.
                if head.isEmpty || f.targetCommit.isEmpty || head == f.targetCommit { return done(f) }
                let deadline = Date().addingTimeInterval(Double(Self.followUpSearchMs) / 1000)
                let log = ["--literal-pathspecs", "log", "--no-merges", "--max-count=\(Queue.followUpCommits)", "--format=%H%x09%s"]
                let range = head + ".." + f.targetCommit
                var searches: [(@escaping () -> Void) -> Void] = []
                func search(_ what: String, _ by: [String], _ paths: [String], _ add: @escaping (inout QueueUpstreamCommit) -> Void) {
                    searches.append { next in
                        let leftMs = Int(deadline.timeIntervalSinceNow * 1000)
                        guard leftMs > 0 else {
                            f.unchecked.append("\(f.target)'s history for \(what) (git didn't answer in time)")
                            return next()
                        }
                        self.runGitAsync(arguments: log + by + [range, "--"] + paths, currentDirectory: root, timeoutMs: leftMs) { r in
                            guard r.succeeded, !r.timedOut else {
                                f.unchecked.append("\(f.target)'s history for \(what) (git didn't answer in time)")
                                return next()
                            }
                            for line in r.stdout.split(separator: "\n") {
                                let parts = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
                                let commit = String(parts[0])
                                var at = f.commits.firstIndex { $0.commit == commit }
                                if at == nil {
                                    f.commits.append(QueueUpstreamCommit(commit: commit, subject: parts.count > 1 ? String(parts[1]) : ""))
                                    at = f.commits.count - 1
                                }
                                add(&f.commits[at!])
                            }
                            next()
                        }
                    }
                }
                for test in tests {
                    let name = test.components(separatedBy: "::").last ?? test
                    let add: (inout QueueUpstreamCommit) -> Void = { c in if !c.tests.contains(test) { c.tests.append(test) } }
                    search(test, ["--fixed-strings", "--grep=" + name], [], add)
                    // A word of its own: macOS's regex words are [[:<:]] and [[:>:]]
                    // (Linux's git takes \b there).
                    let identifier = name.range(of: "^\\w+$", options: .regularExpression) != nil
                    search(test, [identifier ? "-G[[:<:]]\(name)[[:>:]]" : "-S" + name], [], add)
                }
                for file in files {
                    search(file, [], [file]) { c in if !c.files.contains(file) { c.files.append(file) } }
                }
                self.queueInTurn(searches) {
                    var seen: Set<String> = []
                    f.unchecked = f.unchecked.filter { seen.insert($0).inserted }
                    done(f)
                }
            }
        }
    }

    /// queue_add with --fix-of (or --test, --distinct, --uncertain, --check):
    /// compared with the queue and the default branch first. An agent's that
    /// may be known already is held, not added; yours is added, and you're
    /// told what was found. `--check` compares only.
    func queueAddFix(client: ControlClient, req: [String: JSONValue], root: String, agent: Bool, adder: String) {
        func fail(_ e: String) { replyControl(client, ipcFail(e)) }
        func text(_ k: String) -> String { (req[k]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        var finding = QueueFollowUp()
        finding.fixOf = text("fix_of").lowercased()
        finding.fromItem = text("_from_item")
        finding.distinct = text("distinct")
        finding.uncertain = text("uncertain")
        if finding.fixOf.isEmpty {
            return fail("--test, --distinct, --uncertain and --check go with --fix-of <id>: they're about a fix item")
        }
        for k in ["distinct", "uncertain"] {
            if req[k] != nil && text(k).isEmpty { return fail("--\(k) needs your reason") }
            if text(k).count > 4000 { return fail("Keep --\(k)'s reason under 4000 characters") }
        }
        if !finding.distinct.isEmpty && !finding.uncertain.isEmpty {
            return fail("Give --distinct or --uncertain, not both: either you can tell it's another problem or you can't")
        }
        for v in req["tests"]?.arrayValue ?? [] {
            let t = Queue.simplified(v.stringValue ?? "")
            if !t.isEmpty && !finding.tests.contains(t) { finding.tests.append(t) }
        }
        // A spec file's own front matter isn't its spec.
        let raw = req["text"]?.stringValue ?? ""
        finding.spec = raw
        if raw.hasPrefix("---"), case .success(let parsed) = Queue.parseItem(raw, id: "") {
            finding.spec = parsed.body
            if finding.tests.isEmpty { finding.tests = parsed.tests }
        }
        let checkOnly = req["check"]?.boolValue == true
        let fd = client.fd
        queueFollowUpFacts(root, finding: finding, ask: agent || checkOnly) { [weak self] facts in
            // Its asker is gone: adding it now would surprise whoever tries again.
            guard let self, let c = self.controlClients[fd], !c.closed else { return }
            // Against the queue as it is now, and added in the same step: of
            // two reports of one failure, the second sees the first.
            let check = Queue.checkFollowUp(finding, items: Queue.loadItems(Queue.queueDir(root)), facts: facts)
            if checkOnly {
                var out = check.json
                out["held"] = .bool(check.held)
                out["added"] = .bool(false)
                if !check.message.isEmpty { out["message"] = .string(check.message) }
                return self.replyControl(c, ipcOk(out))
            }
            // What you add is added: you're told, not asked.
            if agent && check.held {
                var out = ipcFail(check.message)
                out["held"] = .object(check.json)
                return self.replyControl(c, out)
            }
            var add = req
            if agent && !check.note.isEmpty {
                add["text"] = .string(raw.trimmingCharacters(in: .whitespacesAndNewlines) + "\n\n" + check.note)
            }
            var res = self.queueAdd(root: root, req: add, agent: agent, adder: adder, restricted: client.restricted)
            if res["ok"]?.boolValue == true, !check.json.isEmpty, case .object(var out)? = res["result"] {
                out["checked"] = .object(check.json)
                res["result"] = .object(out)
            }
            self.replyControl(c, res)
            if res["ok"]?.boolValue == true {
                self.queueChanged(root)
                self.queueTick(root)
            }
        }
    }
}
