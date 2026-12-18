import CryptoKit
import Foundation

// Comparing failures with the pinned base (cortland-linux src/queue.h,
// "Comparing failures with the pinned base"). Checks that fail in a way the
// worker could fix are run again on the item's pinned base commit (never
// where its base branch is now), in a disposable detached worktree, with the
// same commands and environment. Each failing test (or check, when its tests
// can't be read) then gets a class:
//   regression    fails here, and the base ran it and it passed there
//   baseline      fails on the base too
//   intermittent  failed in the run and passed alone (verify's replay)
//   environment   never finished: gave up waiting for a lock, or was stopped
//   unknown       nothing to compare it with (why says what was missing)
// Only regressions go to the worker in an automatic round; everything else
// is kept for the review and the person.

public struct FailureVerdict: Codable, Equatable, Sendable {
    /// The check's name.
    public var check: String
    /// The failing test; "": the check as a whole.
    public var test: String
    /// regression, baseline, intermittent, environment, unknown
    public var kind: String
    public var why: String

    public init(check: String, test: String, kind: String, why: String) {
        self.check = check
        self.test = test
        self.kind = kind
        self.why = why
    }

    public var label: String { test.isEmpty ? check : check + ": " + test }

    enum CodingKeys: String, CodingKey {
        case check, test, why
        case kind = "class"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        check = try c.decode(String.self, forKey: .check)
        test = try c.decodeIfPresent(String.self, forKey: .test) ?? ""
        kind = try c.decode(String.self, forKey: .kind)
        why = try c.decodeIfPresent(String.self, forKey: .why) ?? ""
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(check, forKey: .check)
        try c.encode(kind, forKey: .kind)
        try c.encode(why, forKey: .why)
        if !test.isEmpty { try c.encode(test, forKey: .test) }
    }
}

/// `{state, commit, failures: [{check, class, why, test?}], why?, base?}`.
public struct BaseComparison: Codable, Equatable, Sendable {
    /// "compared" (the base ran now), "reused" (a stored base result for the
    /// same inputs), "unknown" (it couldn't be compared: `why`).
    public var state = ""
    /// The pinned base commit.
    public var commit = ""
    public var why = ""
    public var failures: [FailureVerdict] = []
    /// The base's result as kept, when it ran.
    public var base: Verify.BaselineResult?

    public init() {}

    public static let classes = ["regression", "baseline", "intermittent", "environment", "unknown"]

    public func labels(_ kind: String) -> [String] { failures.filter { $0.kind == kind }.map(\.label) }
    public var hasRegression: Bool { !labels("regression").isEmpty }

    /// "1 new, 2 failing on the base too, 1 unknown (why)": for the item's reason.
    public var summary: String {
        var parts: [String] = []
        for (kind, words) in [("regression", "new"), ("baseline", "failing on the base too"),
                              ("intermittent", "suspected intermittent"), ("environment", "that couldn't finish"),
                              ("unknown", "unknown")] {
            let n = labels(kind).count
            if n > 0 { parts.append("\(n) \(words)") }
        }
        var out = parts.joined(separator: ", ")
        if !why.isEmpty { out += " (\(why))" }
        return out
    }

    /// Each regression, for what the worker is told.
    public var regressionDetail: String {
        failures.filter { $0.kind == "regression" }.map { "\($0.label) (new: \($0.why))" }.joined(separator: "; ")
    }

    enum CodingKeys: String, CodingKey { case state, commit, why, failures, base }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        state = try c.decode(String.self, forKey: .state)
        commit = try c.decodeIfPresent(String.self, forKey: .commit) ?? ""
        why = try c.decodeIfPresent(String.self, forKey: .why) ?? ""
        failures = try c.decodeIfPresent([FailureVerdict].self, forKey: .failures) ?? []
        base = try c.decodeIfPresent(Verify.BaselineResult.self, forKey: .base)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(state, forKey: .state)
        try c.encode(commit, forKey: .commit)
        try c.encode(failures, forKey: .failures)
        if !why.isEmpty { try c.encode(why, forKey: .why) }
        try c.encodeIfPresent(base, forKey: .base)
    }

    // MARK: - Classifying

    private static func shortSha(_ sha: String) -> String { String(sha.prefix(12)) }

    /// A check that failed or ran too long: what the base could explain.
    private static func explainable(_ c: Verify.CheckJSON) -> Bool {
        (c.state == "failed" || c.state == "timed_out") && c.intermittent != true
    }

    /// How many of the checks, in order, the base must run: through the last
    /// one that failed in a way the worker could fix. 0: none did.
    public static func baselineThrough(_ checks: [Verify.CheckJSON]) -> Int {
        (checks.lastIndex(where: explainable) ?? -1) + 1
    }

    /// Why the item's own result can't be compared with any base: no pinned
    /// base commit, its checks ran with uncommitted changes (not a commit)
    /// or on work not known to be committed (`commitNote`), or what its
    /// checks ran isn't known. "" when it can.
    public static func baselineRefusal(baseCommit: String, uncommitted: [String], commitNote: String = "",
                                       evidence: Verify.Evidence) -> String {
        if baseCommit.isEmpty {
            return "no base commit was pinned when its branch was made, and the base branch as it is now isn't one"
        }
        if !uncommitted.isEmpty {
            return "its checks ran with uncommitted changes (\(uncommitted.prefix(3).joined(separator: ", "))"
                + (uncommitted.count > 3 ? " and \(uncommitted.count - 3) more" : "") + "), so they weren't for a commit"
        }
        if !commitNote.isEmpty { return "whether its checks ran on committed work isn't known (\(commitNote))" }
        if evidence.config.isEmpty { return "what its checks ran isn't known (no fingerprint of their commands)" }
        return ""
    }

    /// Why the base's outcome can't stand for `baseCommit` with the item's
    /// inputs: it couldn't run, its checkout wasn't that commit or wasn't
    /// clean or changed while it ran, its commands or environment differ from
    /// the item's, or it stopped before `through` checks. "" when it can.
    public static func baselineIncomparable(itemEvidence: Verify.Evidence, outcome: Verify.BaselineOutcome,
                                            baseCommit: String, through: Int) -> String {
        let res: Verify.BaselineResult
        switch outcome {
        case .failed(let error):
            return "the base's checks couldn't run: \(error.isEmpty ? "no reason given" : error)"
        case .ran(let r):
            res = r
        }
        let e = res.evidence
        if e.revision.isEmpty || e.revision != baseCommit {
            return "the base's checks ran on \(e.revision.isEmpty ? "an unknown commit" : shortSha(e.revision)), "
                + "not the pinned base \(shortSha(baseCommit))"
        }
        if e.clean != true { return "the base's checkout had changes before its checks ran" }
        if e.inputsChanged { return "the base's files changed while its checks ran" }
        if e.config.isEmpty || e.config != itemEvidence.config {
            return "the base ran other checks than the item's (their commands or limits differ)"
        }
        if e.environment.isEmpty || e.environment != itemEvidence.environment {
            return "the base's checks ran in another environment than the item's"
        }
        if res.checks.count < through { return "the base's checks stopped before the ones that failed here" }
        return ""
    }

    /// Each failing test of the item's checks, classed against the base's
    /// checks. `unknownWhy` set: nothing was compared, and every failure the
    /// base could have explained is unknown.
    public static func compare(itemChecks: [Verify.CheckJSON], base: Verify.BaselineResult?, baseCommit: String,
                               unknownWhy: String = "") -> BaseComparison {
        var out = BaseComparison()
        out.commit = baseCommit
        out.why = unknownWhy
        out.state = unknownWhy.isEmpty ? "compared" : "unknown"
        if unknownWhy.isEmpty { out.base = base }
        let baseChecks = base?.checks ?? []
        func baseCheck(_ i: Int, _ name: String) -> Verify.CheckJSON? {
            if i < baseChecks.count, baseChecks[i].name == name { return baseChecks[i] }
            return baseChecks.first { $0.name == name }
        }
        let at = shortSha(baseCommit)
        for (i, c) in itemChecks.enumerated() {
            if c.state == "passed" { continue }
            if c.intermittent == true {
                out.failures.append(FailureVerdict(check: c.name, test: c.replay?.test ?? "", kind: "intermittent",
                                                   why: "failed in the run, passed when run again alone"))
                continue
            }
            if !explainable(c) {
                let why = c.reason ?? ""
                out.failures.append(FailureVerdict(check: c.name, test: "", kind: "environment",
                                                   why: why.isEmpty ? "it didn't finish (\(c.state))" : why))
                continue
            }
            var tests = c.tests ?? []
            if tests.isEmpty { tests = [""] }  // the check as a whole
            let reproduced = c.replay.map { $0.state != "passed" } ?? false
            let b = unknownWhy.isEmpty ? baseCheck(i, c.name) : nil
            let baseTests = b?.tests ?? []
            for test in tests {
                var f = FailureVerdict(check: c.name, test: test, kind: "unknown", why: unknownWhy)
                if !unknownWhy.isEmpty {
                    // As said.
                } else if let b {
                    if b.state == "passed" {
                        f.kind = "regression"
                        f.why = "\(c.name) passes on the base \(at)"
                    } else if b.state == "failed" || b.state == "timed_out" {
                        if test.isEmpty {
                            f.kind = "baseline"
                            f.why = "\(c.name) fails on the base \(at) too"
                        } else if baseTests.contains(test) {
                            f.kind = "baseline"
                            f.why = "\(test) fails on the base \(at) too"
                        } else if b.exitKind == "exit" && !baseTests.isEmpty {
                            // The base's run got through its tests and named
                            // others: this one passed there.
                            f.kind = "regression"
                            f.why = "\(test) passes on the base \(at) (its check fails there in other tests only)"
                        } else {
                            f.why = "\(c.name) failed on the base \(at) too, without naming \(test)"
                        }
                    } else {
                        f.why = "\(c.name) didn't finish on the base \(at) (\(b.state))"
                    }
                } else {
                    f.why = "the base didn't run \(c.name)"
                }
                if f.kind == "regression" && reproduced { f.why += ", and failed again alone" }
                out.failures.append(f)
            }
        }
        return out
    }

    /// Base results kept for reuse, by what they depend on: the commit, the
    /// checks' config fingerprint, the environment fingerprint and whether
    /// they ran sandboxed.
    public static func baselineKey(baseCommit: String, config: String, environment: String, sandboxed: Bool) -> String {
        let text = [baseCommit, config, environment, sandboxed ? "sandboxed" : "host"].joined(separator: "\n")
        return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Running it

    /// `git -C dir <args>`, calling back on the caller's loop.
    public typealias Git = (_ dir: String, _ args: [String], _ next: @escaping (ProcessResult?) -> Void) -> Void
    /// Runs the checkout's checks in `dir` (a worktree of the base), their
    /// first `through` commands (`VerifyModel.runBaseline`, `HeadlessChecks.runBaseline`).
    public typealias RunBaseline = (_ dir: String, _ through: Int, _ done: @escaping (Verify.BaselineOutcome) -> Void) -> Void

    /// The whole comparison for a failed run: the base's checks in a
    /// throwaway detached worktree of `baseCommit` under `runsDir`, made from
    /// `repository` and removed once they end, then each failure classed.
    /// Nothing is run when no failure could be explained by the base, or
    /// when `refusal` (`baselineRefusal`) says the item's result can't be
    /// compared: those come back unknown, with why.
    public static func run(itemChecks: [Verify.CheckJSON], itemEvidence: Verify.Evidence, baseCommit: String,
                           repository: String, runsDir: String, refusal: String = "", git: @escaping Git,
                           runBaseline: @escaping RunBaseline, done: @escaping (BaseComparison) -> Void) {
        if !refusal.isEmpty { return done(compare(itemChecks: itemChecks, base: nil, baseCommit: baseCommit, unknownWhy: refusal)) }
        let through = baselineThrough(itemChecks)
        if through == 0 { return done(compare(itemChecks: itemChecks, base: nil, baseCommit: baseCommit)) }
        try? FileManager.default.createDirectory(atPath: runsDir, withIntermediateDirectories: true)
        let dir = (runsDir as NSString).appendingPathComponent("base-" + UUID().uuidString.prefix(12).lowercased())
        git(repository, ["worktree", "add", "--detach", "--quiet", dir, baseCommit]) { added in
            guard let added, added.succeeded else {
                let error = added?.stderr.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return done(compare(itemChecks: itemChecks, base: nil, baseCommit: baseCommit,
                                    unknownWhy: "the base's checkout couldn't be made: \(error.isEmpty ? "git failed" : error)"))
            }
            runBaseline(dir, through) { outcome in
                git(repository, ["worktree", "remove", "--force", dir]) { _ in
                    try? FileManager.default.removeItem(atPath: dir)
                    let why = baselineIncomparable(itemEvidence: itemEvidence, outcome: outcome, baseCommit: baseCommit,
                                                   through: through)
                    var base: Verify.BaselineResult?
                    if case .ran(let r) = outcome { base = r }
                    done(compare(itemChecks: itemChecks, base: base, baseCommit: baseCommit, unknownWhy: why))
                }
            }
        }
    }
}
