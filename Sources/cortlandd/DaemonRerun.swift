import CortlandCore
import CortlandDaemonProtocol
import Foundation

// Checks GitHub cancelled or couldn't start: why, asked once per job, and
// Re-run CI (CortlandCore's QueueRerun.swift).

extension QI {
    /// The GitHub Actions job a check's URL names, when it's in `pr`'s repository.
    struct ActionsJob {
        var host = "", repo = "", run = "", id = ""
    }

    static func actionsJob(_ check: JSONValue, of pr: QueueRemotePr) -> ActionsJob? {
        func match(_ s: String, _ pattern: String) -> [String]? {
            guard let re = try? NSRegularExpression(pattern: pattern),
                  let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) else { return nil }
            return (1..<m.numberOfRanges).map { Range(m.range(at: $0), in: s).map { String(s[$0]) } ?? "" }
        }
        let repo = "\\Ahttps://([A-Za-z0-9.-]+)/([A-Za-z0-9._-]+/[A-Za-z0-9._-]+)"
        guard let of = match(pr.url, repo + "/pull/\\d+/?\\z"),
              let m = match(check.objectValue?["url"]?.stringValue ?? "", repo + "/actions/runs/(\\d+)/job/(\\d+)"),
              m[0] == of[0], m[1] == of[1] else { return nil }
        return ActionsJob(host: m[0], repo: m[1], run: m[2], id: m[3])
    }

    /// `pr`'s checks with why GitHub stopped the ones it did. Each job is
    /// asked about once, whatever came of it; jobs there's no time for now
    /// wait for the next lookup.
    static func withStopReasons(_ root: String, _ pr: QueueRemotePr, cache: IntegrationCache) -> [JSONValue] {
        let started = Date()
        var reasons: [String: QueueStopReason] = [:]
        for c in pr.checkList where Queue.isStopped(c) {
            guard let job = actionsJob(c, of: pr), let url = c.objectValue?["url"]?.stringValue else { continue }
            cache.stopReasonLock.lock()
            defer { cache.stopReasonLock.unlock() }
            if let known = cache.locked({ cache.stopReasons[url] }) {
                reasons[url] = known
                continue
            }
            if Date().timeIntervalSince(started) > 20 { continue }
            func api(_ path: String) -> BGRun {
                gh(root, ["api", "--hostname", job.host, "repos/\(job.repo)/\(path)"], cache: cache, timeoutMs: 10_000)
            }
            var reason = QueueStopReason()
            let j = api("actions/jobs/\(job.id)")
            if j.ok {
                let notes = api("check-runs/\(job.id)/annotations")
                if notes.ok { reason = Queue.stopReason(job: Data(j.out.utf8), annotations: Data(notes.out.utf8)) }
            }
            cache.locked { cache.stopReasons[url] = reason }
            reasons[url] = reason
        }
        return Queue.withStopReasons(pr.checkList, reasons)
    }
}

extension DaemonServer {
    /// Re-run CI: asks GitHub to run the PR's cancelled jobs again. Only as
    /// the person clicks it (Queue.agentMay refuses an agent's pane).
    func queueRerunCi(client: ControlClient, root: String, sid: String) {
        let reply: ([String: JSONValue]) -> Void = { [weak self] o in if !client.closed { self?.replyControl(client, o) } }
        guard Queue.isStackId(sid) || Queue.isItemId(sid) else {
            return reply(ipcFail("queue_rerun_ci needs a stack id (s…) or an item id (q…)"))
        }
        // One at a time: a second click would be refused as already running.
        let busy = "rerun\n" + root + "\n" + sid
        let cache = queueBG()
        guard cache.locked({ cache.inFlight.insert(busy).inserted }) else {
            return reply(ipcFail("Nothing was re-run: \(sid)'s CI is being re-run already"))
        }
        struct Found {
            var error = "", prUrl = "", checks = ""
            var runs: [String] = []
        }
        inBackground({ () -> Found in
            var f = Found()
            func no(_ why: String) -> Found {
                f.error = "Nothing was re-run: " + why
                return f
            }
            let unit = QI.fixableUnit(root, sid, def: QI.defaultBranch(root), mark: \.prRepair)
            f.error = unit.open == nil ? unit.error : QI.heldText(sid, unit.rd)
            if !f.error.isEmpty { return f }
            if unit.prUrl.isEmpty { return no("\(sid) has no pull request") }
            f.prUrl = unit.prUrl
            // As GitHub has it now.
            let key = QI.prKey(root, unit.prUrl)
            QI.integrationLookUp(root, IntegrationLookups(prUrls: [unit.prUrl]), cache: cache)
            let pr = cache.locked { Queue.withReruns(cache.prs[key] ?? QueueRemotePr(), cache.reruns[key] ?? [:]) }
            let name = "PR #\(Queue.prNumber(unit.prUrl))"
            if !pr.ok { return no("couldn't ask GitHub about \(name): \(pr.error)") }
            if !pr.isOpen { return no("\(name) is \(pr.state.lowercased()), not open") }
            if pr.headRefOid != unit.rd.commit { return no("\(name) isn't at the accepted \(QI.shortSha(unit.rd.commit))") }
            f.checks = pr.checks
            let failing = pr.checkList.filter { $0.objectValue?["state"]?.stringValue == "fail" }
            if let failed = failing.first(where: { !Queue.isStopped($0) }) {
                return no("\(failed.objectValue?["name"]?.stringValue ?? "a check") ran and failed. Repair PR is for that")
            }
            if failing.isEmpty { return f }  // passed or running by now
            var urls: [String: [String]] = [:]  // run → its stopped checks
            var jobs: [QI.ActionsJob] = []
            for c in failing {
                guard let job = QI.actionsJob(c, of: pr), let url = c.objectValue?["url"]?.stringValue else { continue }
                if urls[job.run] == nil { jobs.append(job) }
                urls[job.run, default: []].append(url)
            }
            if jobs.isEmpty { return no("GitHub Actions didn't run these checks. Re-run them where they ran") }
            for job in jobs {
                let r = QI.gh(root, ["run", "rerun", job.run, "--failed", "-R", job.host + "/" + job.repo], cache: cache)
                let why = r.ok ? "" : Queue.rerunRefusal(r.err.isEmpty ? r.out : r.err)
                cache.locked {
                    for u in urls[job.run] ?? [] { cache.reruns[key, default: [:]][u] = QueueRerun(at: QI.nowMs(), error: why) }
                }
                if r.ok { f.runs.append(job.run) } else if f.error.isEmpty { f.error = "Re-run CI failed: \(why)" }
            }
            return f
        }) { [weak self] f in
            cache.locked { _ = cache.inFlight.remove(busy) }
            guard let self else { return }
            if !f.prUrl.isEmpty { self.queueChanged(root) }  // the card says what came of it
            if !f.runs.isEmpty { self.queueIntegrationLookUp(root, IntegrationLookups(prUrls: [f.prUrl])) }
            if !f.error.isEmpty { return reply(ipcFail(f.error)) }
            reply(ipcOk(["unit": .string(sid), "ci": .string(f.runs.isEmpty ? f.checks : "pending"),
                         "runs": .array(f.runs.map { .string($0) })]))
        }
    }
}
