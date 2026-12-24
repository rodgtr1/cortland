import Foundation

// The proof card's pure parts (cortland-linux src/proofcard.{h,cpp}): the
// verdict, how each part was judged, the request's checklist, and what Send
// it back says. The window's ProofCardController shows them.
public enum ProofCard {
    /// What the checks say: `state` as the inbox has it ("running", "passed",
    /// "failed", "fixing", "approval", "error", "stopped"; empty when none
    /// ran), with how many of `total` commands passed or failed.
    public struct Checks: Equatable, Sendable {
        public var state = ""
        public var passed = 0
        public var failed = 0
        public var total = 0
        public init(state: String = "", passed: Int = 0, failed: Int = 0, total: Int = 0) {
            self.state = state
            self.passed = passed
            self.failed = failed
            self.total = total
        }
    }

    /// What the risky change alarm found: how many warnings, and whether one
    /// needs the person.
    public struct Risk: Equatable, Sendable {
        public var count = 0
        public var counts = false
        public init(count: Int = 0, counts: Bool = false) {
            self.count = count
            self.counts = counts
        }
    }

    /// How the parts were judged, counted.
    public struct Tally: Equatable, Sendable {
        public var total = 0, verified = 0, observed = 0, reported = 0, unverified = 0, failed = 0, blocked = 0,
                   pending = 0
        public init() {}
    }

    public static func tally(_ p: Proof.Submission) -> Tally {
        var t = Tally()
        for part in p.parts {
            t.total += 1
            switch Proof.evidence(part) {
            case .verified: t.verified += 1
            case .observed: t.observed += 1
            case .reported: t.reported += 1
            case .unverified: t.unverified += 1
            case .failed: t.failed += 1
            case .blocked: t.blocked += 1
            case .pending: t.pending += 1
            }
        }
        return t
    }

    /// What the person asked for against the parts: `known` when the request
    /// had a checklist.
    public struct Coverage: Equatable, Sendable {
        public var known = false
        public var asked = 0
        public var missing = 0
        public init(known: Bool = false, asked: Int = 0, missing: Int = 0) {
            self.known = known
            self.asked = asked
            self.missing = missing
        }
    }

    public static func coverage(_ p: Proof.Submission) -> Coverage {
        guard !p.asked.isEmpty else { return Coverage() }
        let missing = Proof.coverage(p.asked, p.parts).filter(\.isEmpty).count
        return Coverage(known: true, asked: p.asked.count, missing: missing)
    }

    public struct Verdict: Equatable, Sendable {
        /// "Works. All 3 checks passed, no risky changes found, both parts verified."
        public var text = ""
        /// "good", "warn", "bad" or "neutral"
        public var tone = ""
        /// What the card says quietly under the verdict; empty for nothing.
        public var note = ""
    }

    private static func capitalized(_ s: String) -> String {
        guard let first = s.first else { return s }
        return first.uppercased() + s.dropFirst()
    }

    /// "Works." only when the checks passed, nothing risky was found, every
    /// part is verified, and the request's checklist is covered; with no
    /// checklist it's "Works as far as shown.". A failed part or check is
    /// "Doesn't work."; anything still running "Not checked yet."; anything
    /// else "Needs a look.".
    public static func verdict(checks c: Checks, risk: Risk, tally t: Tally, coverage cover: Coverage,
                               proofSent: Bool) -> Verdict {
        var clauses: [String] = []
        let s = c.state
        let checksFailed = s == "failed" || s == "fixing"
        if s == "passed" {
            clauses.append(c.total > 1 ? "all \(c.total) checks passed" : c.total == 1 ? "the check passed" : "checks passed")
        } else if checksFailed {
            clauses.append(c.total > 0 && c.failed > 0 ? "\(c.failed) of \(c.total) checks failed" : "checks failed")
        } else if s == "running" {
            clauses.append("checks are still running")
        } else if s == "approval" {
            clauses.append("checks wait for your approval")
        } else if s == "error" {
            clauses.append("checks can't run")
        } else if s == "stopped" {
            clauses.append("checks stopped")
        } else {
            clauses.append("no checks ran")
        }
        clauses.append(risk.count == 0 ? "no risky changes found"
                       : risk.count == 1 ? "1 risky change found" : "\(risk.count) risky changes found")
        if !proofSent {
            clauses.append("no proof sent")
        } else if t.total > 0 {
            if t.verified == t.total {
                clauses.append(t.total == 1 ? "the part verified" : t.total == 2 ? "both parts verified"
                               : "all \(t.total) parts verified")
            } else if t.total == 1 {
                clauses.append("the part isn't verified")
            } else {
                clauses.append("\(t.verified) of \(t.total) parts verified")
            }
            func add(_ n: Int, _ one: String, _ many: String) {
                if n == 1 { clauses.append(one) } else if n > 1 { clauses.append(String(format: many, n)) }
            }
            add(t.failed, "1 failed", "%d failed")
            add(t.blocked, "1 couldn't run", "%d couldn't run")
            add(t.pending, "1 still running", "%d still running")
            add(t.observed, "1 seen but not checked", "%d seen but not checked")
            add(t.reported, "1 only the agent's word", "%d only the agent's word")
            add(t.unverified, "1 with no proof", "%d with no proof")
        } else {
            clauses.append("no parts listed")
        }
        if cover.known && cover.missing == 1 && cover.asked == 1 { clauses.append("the one thing asked for has no part") }
        else if cover.known && cover.missing == 1 { clauses.append("1 of \(cover.asked) things asked for has no part") }
        else if cover.known && cover.missing > 1 { clauses.append("\(cover.missing) of \(cover.asked) things asked for have no part") }

        var v = Verdict()
        if !cover.known { v.note = "Coverage unknown: the request has no single checklist." }
        let lead: String
        let allVerified = proofSent && t.total > 0 && t.verified == t.total
        if checksFailed || s == "error" || t.failed > 0 {
            lead = "Doesn't work."
            v.tone = "bad"
        } else if s == "running" || s == "approval" || t.pending > 0 {
            lead = "Not checked yet."
            v.tone = "warn"
        } else if risk.count > 0 || !allVerified || cover.missing > 0 {
            lead = "Needs a look."
            v.tone = risk.counts ? "bad" : "warn"
        } else if s == "passed" && cover.known {
            lead = "Works."
            v.tone = "good"
        } else if s == "passed" {
            // Everything shown holds, but nothing says it's everything asked.
            lead = "Works as far as shown."
            v.tone = "neutral"
        } else {
            lead = "Looks done."
            v.tone = "neutral"
        }
        v.text = lead + " " + capitalized(clauses.joined(separator: ", ")) + "."
        return v
    }

    /// One part as the card shows it.
    public struct Item: Equatable, Sendable {
        public var asked: String
        public var kind: String
        /// The agent's words, "No proof" when it has none and nothing ran.
        public var proof: String
        /// The agent's words, possibly empty.
        public var claim: String
        /// "agent" or "cortland".
        public var source: String
        public var evidence: Proof.Evidence
        public var evidenceText: String
        public var proved: Bool
        public var run: String
        public var assertions: [Proof.Assertion]
        /// Indices into the request's checklist.
        public var covers: [Int]
        /// Command and screenshot parts Cortland ran.
        public var ranState = ""
        public var status = ""
        public var exitCode = -1
        public var output = ""
        public var outputLines = 0
        public var cut = false
        public var steps: [String] = []
        public var shots: [Proof.Shot] = []
        public var error = ""
        public var failedStep = -1
    }

    public static func checklist(_ p: Proof.Submission) -> [Item] {
        var coverBy = [[Int]](repeating: [], count: p.parts.count)
        for (r, by) in Proof.coverage(p.asked, p.parts).enumerated() { for i in by { coverBy[i].append(r) } }
        return p.parts.enumerated().map { i, part in
            let text = part.proof.trimmedText
            let e = Proof.evidence(part)
            let cortland = part.runs || part.shoots
            var item = Item(asked: part.asked.trimmedText, kind: part.kind.isEmpty ? "note" : part.kind, proof: text,
                            claim: text, source: cortland ? "cortland" : "agent", evidence: e,
                            evidenceText: Proof.evidenceText(e), proved: e == .verified, run: "",
                            assertions: Proof.assertions(part), covers: coverBy[i])
            let lines = part.ran.output.isEmpty ? 0 : part.ran.output.filter { $0 == "\n" }.count + 1
            if part.shoots {
                item.ranState = part.ran.state
                item.status = Proof.ranText(part)
                item.steps = part.steps.map(Proof.stepText)
                item.shots = part.ran.shots
                let st = part.ran.state
                item.error = st == "failed" || st == "error" || st == "skipped" ? part.ran.note : ""
                item.failedStep = part.ran.failedStep
                item.output = part.ran.output
                item.outputLines = lines
            } else if part.runs {
                item.run = part.run
                item.ranState = part.ran.state
                item.status = Proof.ranText(part)
                item.exitCode = part.ran.exitCode
                item.output = part.ran.output
                item.outputLines = lines
                item.cut = part.ran.cut
            } else {
                item.proof = text.isEmpty ? "No proof" : text
            }
            return item
        }
    }

    /// A file behind the proof, for the card's list of links.
    public struct RawFile: Equatable, Sendable {
        public var title: String
        public var path: String
        public init(title: String, path: String) {
            self.title = title
            self.path = path
        }
    }

    /// What the card is made from: the proof as the agent sent it, then the
    /// whole output of each part that has any.
    public static func rawFiles(_ p: Proof.Submission) -> [RawFile] {
        var files: [RawFile] = []
        if !p.sentFile.isEmpty { files.append(RawFile(title: "The proof as sent", path: p.sentFile)) }
        for (i, part) in p.parts.enumerated() where !part.ran.outputFile.isEmpty {
            files.append(RawFile(title: "Part \(i + 1): \(part.shoots ? "page errors" : "full output")", path: part.ran.outputFile))
        }
        return files
    }

    /// The expected results the card lists for a part, and how many it folds
    /// into one line: with the output right below, those that held only
    /// repeat it. One that held but doesn't count is listed, with why.
    public static func shownAssertions(_ item: Item) -> (shown: [Proof.Assertion], folded: Int) {
        guard !item.output.isEmpty else { return (item.assertions, 0) }
        let shown = item.assertions.filter { $0.state != "held" || !$0.counts }
        return (shown, item.assertions.count - shown.count)
    }

    /// Files a browser shows or runs, for `siteHint`. Wider than
    /// `Proof.interfaceGlobs` in scripts, narrower in templates.
    public static let siteGlobs = [
        "*.html", "*.htm", "*.css", "*.scss", "*.sass", "*.less", "*.js", "*.jsx", "*.ts", "*.tsx", "*.vue",
        "*.svelte", "*.astro",
    ]

    public struct SiteHint: Equatable, Sendable {
        public var title: String
        public var text: String
    }

    /// Site files changed, no screenshots came, and `[proof]` doesn't say how
    /// to start the site: what to set.
    public static func siteHint(changed: [String], config: Proof.Config, _ p: Proof.Submission) -> SiteHint? {
        guard config.serve.isEmpty || config.url.isEmpty, p.site.isEmpty,
              !p.parts.contains(where: { !$0.ran.shots.isEmpty }),
              changed.contains(where: { Proof.matchesAny(siteGlobs, $0) }) else { return nil }
        var set: [String] = []
        if config.serve.isEmpty { set.append("serve to the command that starts it (such as \"npm run dev\")") }
        if config.url.isEmpty { set.append("url to the address it answers at (such as \"http://localhost:3000\")") }
        return SiteHint(title: "No screenshots: Cortland doesn't know how to start this site",
                        text: "In .cortland/verify.toml, under [proof], set " + set.joined(separator: " and ") + ".")
    }

    /// The request's checklist: each item's state ("verified": a verified
    /// part covers it; "weak": only parts that aren't verified; "missing":
    /// none) and the parts that cover it.
    public struct Asked: Equatable, Sendable {
        public var asked: String
        public var state: String
        public var parts: [Int]
    }

    public static func askedList(_ p: Proof.Submission) -> [Asked] {
        let cover = Proof.coverage(p.asked, p.parts)
        return p.asked.enumerated().map { r, item in
            var state = "missing"
            for i in cover[r] {
                if Proof.proved(p.parts[i]) { state = "verified" } else if state == "missing" { state = "weak" }
            }
            return Asked(asked: item, state: state, parts: cover[r])
        }
    }

    /// Parts that aren't verified.
    public static func unproven(_ p: Proof.Submission) -> Int { p.parts.filter { !Proof.proved($0) }.count }

    /// What the person marked a part as, with a note, possibly empty.
    public struct PartMark: Equatable, Sendable {
        public var fine: Bool
        public var note: String
        public init(fine: Bool, note: String = "") {
            self.fine = fine
            self.note = note
        }
    }

    /// The person's marks on one proof's parts.
    public struct Marks: Equatable, Sendable {
        /// The proof they're about (Submission.atMs): a later one's parts may differ.
        public var atMs: Int64
        /// By index into the proof's parts; a part with no mark isn't here.
        public var parts: [Int: PartMark]
        public init(atMs: Int64 = 0, parts: [Int: PartMark] = [:]) {
            self.atMs = atMs
            self.parts = parts
        }

        /// `sent` reached the agent: forgotten, but for any edited since.
        public mutating func forget(_ sent: Marks) {
            guard atMs == sent.atMs else { return }
            parts = parts.filter { sent.parts[$0.key] != $0.value }
        }
    }

    /// What the person said: the note, the parts marked not fine, then those
    /// marked fine. A task's log gets this; the agent gets it in `sendBackText`.
    public static func feedback(note: String, marks: [Int: PartMark] = [:], _ p: Proof.Submission) -> String {
        func marked(_ fine: Bool) -> [String] {
            p.parts.enumerated().compactMap { i, part in
                guard let mark = marks[i], mark.fine == fine else { return nil }
                let note = mark.note.simplifiedText
                return "- Part \(i + 1) (\(part.asked.simplifiedText))" + (note.isEmpty ? "" : ": \(note)")
            }
        }
        var sections = [note.trimmedText].filter { !$0.isEmpty }
        let wrong = marked(false), fine = marked(true)
        if !wrong.isEmpty { sections.append((["Marked not fine:"] + wrong).joined(separator: "\n")) }
        if !fine.isEmpty { sections.append((["Marked fine:"] + fine).joined(separator: "\n")) }
        return sections.joined(separator: "\n\n")
    }

    /// What Send it back gives the agent: the person's feedback, then each
    /// part that isn't verified (nor marked fine) with what it lacks, then
    /// what was asked for and left out.
    public static func sendBackText(note: String, marks: [Int: PartMark] = [:], _ p: Proof.Submission) -> String {
        var lines = ["Sent back from the proof card:", feedback(note: note, marks: marks, p)]
        var missing: [String] = []
        for (i, part) in p.parts.enumerated() {
            let e = Proof.evidence(part)
            if e == .verified || marks[i]?.fine == true { continue }
            let what = Proof.evidenceText(e)
            let asked = part.asked.simplifiedText
            if part.shoots { missing.append("- \(asked) (screenshots: \(Proof.ranText(part)); \(what))") }
            else if part.runs { missing.append("- \(asked) ($ \(part.run.simplifiedText): \(Proof.ranText(part)); \(what))") }
            else if e == .unverified { missing.append("- \(asked)") }
            else { missing.append("- \(asked) (\(what))") }
        }
        if !missing.isEmpty { lines += ["", "Not verified yet:"] + missing }
        let left = Proof.coverage(p.asked, p.parts).enumerated().filter { $0.element.isEmpty }
            .map { "- " + p.asked[$0.offset].simplifiedText }
        if !left.isEmpty { lines += ["", "Asked for, and no part shows it:"] + left }
        lines += ["", "Fix it, then send proof again with cortland-ctl proof: give each command an \"expect\" and each screenshot part an \"expect\" step, so Cortland can check them. " + ProofFolder.instruction]
        return lines.joined(separator: "\n")
    }

    /// How Merge it finishes the work.
    public enum MergeWay: String, Equatable, Sendable {
        /// A plain pane in the main checkout: nothing to merge.
        case none
        /// A task's worker in the main checkout: task_accept.
        case accept
        /// A linked worktree with a branch: the Merge dialog for it; a task's
        /// worker is then accepted.
        case worktree
    }

    public static func mergeWay(worker: Bool, linkedWorktree: Bool, branch: String) -> MergeWay {
        if linkedWorktree && !branch.isEmpty { return .worktree }
        return worker ? .accept : .none
    }

    public static func mergeHint(_ way: MergeWay, worker: String, branch: String) -> String {
        switch way {
        case .worktree:
            return worker.isEmpty ? "Merges '\(branch)' into the main checkout's branch."
                : "Merges '\(branch)' into the main checkout's branch, then accepts \(worker)."
        case .accept: return "Accepts \(worker)'s work; it's in the main checkout, so there's nothing to merge."
        case .none: return "Nothing to merge: this agent works in the main checkout."
        }
    }
}
