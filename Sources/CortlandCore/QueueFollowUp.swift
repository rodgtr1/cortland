import CortlandDaemonProtocol
import Foundation

// A fix item compared, before it's added, with what the queue and the default
// branch already have (docs/queue.md in the Linux repository, "Before a fix
// item is added"), ported from the Linux app's src/queuefollowup.{h,cpp}. It
// goes by the tests that fail and what the spec says of them, never by
// titles: every fix of a phase inherits the phase's. Pure: cortlandd finds
// the facts (DaemonQueueFollowUp.swift). It decides nothing but whether an
// agent must say more first: it never drops a finding, an item or a draft.

/// A finding to add as a fix item.
public struct QueueFollowUp: Equatable, Sendable {
    public var fixOf = ""
    /// The item its finder works on or reviews, if any.
    public var fromItem = ""
    public var spec = ""
    /// As given (--test); empty: those in the spec.
    public var tests: [String] = []
    /// Why it isn't what was found (--distinct).
    public var distinct = ""
    /// Why that can't be told (--uncertain).
    public var uncertain = ""
    public init() {}
}

/// A commit the default branch has and the finder's branch doesn't.
public struct QueueUpstreamCommit: Equatable, Sendable {
    public var commit = ""
    public var subject = ""
    /// The finding's tests it names or changes lines of.
    public var tests: [String] = []
    /// The finding's source files it changes.
    public var files: [String] = []
    public init(commit: String = "", subject: String = "", tests: [String] = [], files: [String] = []) {
        self.commit = commit
        self.subject = subject
        self.tests = tests
        self.files = files
    }
}

public enum QueueFixedIn: Sendable {
    case unknown, branch, target, elsewhere
}

public struct QueueFollowUpFacts: Sendable {
    /// "origin/main".
    public var target = ""
    /// Empty: not found.
    public var targetCommit = ""
    /// The finder's branch; empty: not known.
    public var branch = ""
    /// Accepted items, by id.
    public var fixedIn: [String: QueueFixedIn] = [:]
    public var commits: [QueueUpstreamCommit] = []
    /// What couldn't be looked at, and why.
    public var unchecked: [String] = []
    public init() {}
}

public struct QueueFollowUpCheck: Sendable {
    /// An agent must narrow it or give its reason first.
    public var held = false
    /// What was found and what to do, when there's any.
    public var message = ""
    /// The spec's "Checked before it was added", or empty.
    public var note = ""
    /// {related: [{id, title, state, fix_of?, tests | names, where, summary}],
    ///  commits: [{commit, subject, tests?, files?}], new_tests, unchecked}
    public var json: [String: JSONValue] = [:]
    public init() {}
}

extension Queue {
    /// Bounds, so a long spec or a busy default branch can't make it slow or long.
    public static let followUpTests = 8  // tests and files looked for in git
    public static let followUpCommits = 5  // commits found for each

    static let followUpNoteHeading = "## Checked before it was added"

    // MARK: - Regular expressions

    private static func re(_ pattern: String, _ options: NSRegularExpression.Options = []) -> NSRegularExpression {
        // swiftlint:disable:next force_try
        try! NSRegularExpression(pattern: pattern, options: options)
    }

    private static let pathRe = re("[\\w.-]*(?:/[\\w.-]+)+|\\b[\\w-]+\\.[a-z]{1,5}\\b")
    private static let nameRe = re("[A-Za-z_]\\w*(?:::[A-Za-z_~]\\w*)*(\\()?")
    private static let camelRe = re("^[a-z]+\\w*[A-Z]\\w*$")
    private static let suiteRe = re("(?:Tests?|_tests?)$|^Test[A-Z]")
    private static let plainTestRe = re("^(?:test_\\w+|test[A-Z]\\w+|Test[A-Z]\\w+|\\w+_test)$")
    private static let sentenceEndRe = re("(?<=[.;!?])\\s+|\\n\\s*\\n")
    private static let aboutTestsRe = re("\\btests?\\b|_tests?\\b|\\bflaky\\b", .caseInsensitive)
    private static let sourceRe = re("[\\w.-]+(?:/[\\w.-]+)*/[\\w-]+(?:\\.[\\w-]+)*\\.[A-Za-z]\\w{0,7}\\b")
    private static let testPathRe = re("(?:^|[/_.-])(?:tests?|spec)(?:[/_.-]|$)", .caseInsensitive)

    private static func matches(_ re: NSRegularExpression, _ s: String) -> Bool {
        re.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) != nil
    }

    private static func replacing(_ re: NSRegularExpression, in s: String, with t: String) -> String {
        re.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: t)
    }

    /// Whether `text` has `word` with a word boundary on each side.
    private static func hasWord(_ text: String, _ word: String) -> Bool {
        matches(re("\\b\(NSRegularExpression.escapedPattern(for: word))\\b"), text)
    }

    // MARK: - Tests and files a spec names

    static func withoutNote(_ spec: String) -> String {
        if spec.hasPrefix(followUpNoteHeading) { return "" }
        guard let r = spec.range(of: "\n" + followUpNoteHeading) else { return spec }
        return String(spec[..<r.lowerBound])
    }

    private static func isCamelCase(_ s: String) -> Bool { matches(camelRe, s) }

    /// A test by its name alone, whatever the sentence says.
    private static func testByName(_ name: String) -> Bool {
        guard let at = name.range(of: "::", options: .backwards) else {
            return name.count >= 8 && matches(plainTestRe, name)
        }
        let scope = bare(String(name[..<at.lowerBound]))
        return scope != "QTest" && matches(suiteRe, scope)
    }

    /// The part after the last "::".
    private static func bare(_ test: String) -> String {
        guard let at = test.range(of: "::", options: .backwards) else { return test }
        return String(test[at.upperBound...])
    }

    private static func addTest(_ to: inout [String], _ test: String) {
        for i in to.indices where sameTest(to[i], test) {
            if test.count > to[i].count { to[i] = test }  // the name with its suite says more
            return
        }
        to.append(test)
    }

    /// The names nameRe finds in `text`, each with whether it's a call ("x(").
    private static func names(_ text: String) -> [(name: String, call: Bool)] {
        let ns = text as NSString
        return nameRe.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { m in
            let call = m.range(at: 1).location != NSNotFound
            var n = ns.substring(with: m.range)
            if call { n.removeLast() }
            return (n, call)
        }
    }

    /// Names of code a spec uses, for a finding that names no test.
    static func codeNames(_ spec: String) -> [String] {
        let text = replacing(pathRe, in: withoutNote(spec), with: " ")
        var out: [String] = []
        for (whole, _) in names(text) {
            let n = bare(whole)
            if n.count >= 8 && n != n.uppercased() && (isCamelCase(n) || n.contains("_")) && !out.contains(n) { out.append(n) }
        }
        return out
    }

    /// "DaemonTests::x" and "x" are one test; "ATests::x" and "BTests::x" aren't.
    public static func sameTest(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        if bare(a) != bare(b) { return false }
        return a.contains("::") != b.contains("::")
    }

    /// The tests a spec says fail ("DaemonTests::x", "test_x", or a camelCase
    /// name in a sentence about tests), in its order. Not what "Checked before
    /// it was added" lists, which names other items' tests.
    public static func testsIn(_ spec: String) -> [String] {
        let text = withoutNote(spec)
        let ns = text as NSString
        var sentences: [String] = []
        var start = 0
        for m in sentenceEndRe.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            sentences.append(ns.substring(with: NSRange(location: start, length: m.range.location - start)))
            start = m.range.location + m.range.length
        }
        sentences.append(ns.substring(from: start))
        var out: [String] = []
        for sentence in sentences where !sentence.isEmpty {
            let about = matches(aboutTestsRe, sentence)
            for (n, call) in names(replacing(pathRe, in: sentence, with: " ")) {
                if testByName(n) || (about && !call && n.count >= 12 && isCamelCase(n)) { addTest(&out, n) }
            }
        }
        return out
    }

    /// An item's: its `tests`, which win, else those in its spec.
    public static func testsOf(_ item: QueueItem) -> [String] { item.tests.isEmpty ? testsIn(item.body) : item.tests }

    /// The source files a spec names (repository-relative, tests left out:
    /// every change touches those).
    public static func sourcesIn(_ spec: String) -> [String] {
        let text = withoutNote(spec)
        let ns = text as NSString
        var out: [String] = []
        for m in sourceRe.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            // Not the rest of an absolute path or a URL.
            if m.range.location > 0, "/:~".contains(ns.substring(with: NSRange(location: m.range.location - 1, length: 1))) {
                continue
            }
            guard let path = plannedPath(ns.substring(with: m.range)).path else { continue }
            if !matches(testPathRe, path) && !out.contains(path) { out.append(path) }
        }
        return out
    }

    // MARK: - The check

    private static func isOpen(_ it: QueueItem) -> Bool { it.state != .done && it.state != .dropped }

    private static func whereName(_ it: QueueItem, _ fixedIn: QueueFixedIn) -> String {
        if it.state == .dropped { return "dropped" }
        if isOpen(it) { return "queued" }
        switch fixedIn {
        case .branch: return "branch"
        case .target: return "target"
        case .elsewhere: return "elsewhere"
        case .unknown: return "unknown"
        }
    }

    private static func whereText(_ w: String, _ it: QueueItem, _ f: QueueFollowUpFacts) -> String {
        let target = f.target.isEmpty ? "the default branch" : f.target
        switch w {
        case "queued": return "\(it.state.rawValue), so it's in the queue already"
        case "dropped": return "dropped by the person\(it.reason.isEmpty ? "" : ": " + it.reason)"
        case "branch": return "accepted, and on this branch"
        case "target": return "accepted and on \(target), but not on this branch"
        case "elsewhere":
            return "accepted on \(it.branch.isEmpty ? "its own branch" : it.branch), on neither \(target) nor this branch"
        default: return "accepted; whether \(target) or this branch has it couldn't be told"
        }
    }

    private static func advice(_ w: String, _ f: QueueFollowUpFacts) -> String {
        let target = f.target.isEmpty ? "the default branch" : f.target
        switch w {
        case "queued": return "If it's the same failure with the same cause, leave it to that item."
        case "dropped": return "Don't bring it back unless something has changed: say what."
        case "branch":
            return "Run it again on this branch's latest commit: if it still fails, that fix didn't hold, which is worth adding."
        case "target":
            return "If it's the same failure, it's fixed upstream: don't fix it here again. Report that this branch needs "
                + "\(target) brought in (the person's step, not yours), and the test run again after."
        case "elsewhere": return "It arrives once that branch is merged: report it as waiting on that."
        default: return "Check its branch before adding another."
        }
    }

    /// The finding against every item in the queue and the commits the
    /// default branch has that the finder's branch doesn't.
    public static func checkFollowUp(_ finding: QueueFollowUp, items: [QueueItem], facts: QueueFollowUpFacts) -> QueueFollowUpCheck {
        let tests = finding.tests.isEmpty ? testsIn(finding.spec) : finding.tests
        let codes = tests.isEmpty ? codeNames(finding.spec) : []
        let plain = simplified(withoutNote(finding.spec))
        let reason = simplified(finding.distinct.isEmpty ? finding.uncertain : finding.distinct)
        func shared(_ a: [String], _ b: [String]) -> [String] { a.filter { x in b.contains { sameTest(x, $0) } } }

        var related: [JSONValue] = [], commits: [JSONValue] = []
        var lines: [String] = [], ids: [String] = [], unanswered: [String] = [], short: [String] = []
        var left: [String] = [], covered: [String] = []
        for it in items {
            if it.id == finding.fromItem { continue }
            let theirs = testsOf(it)
            let w = whereName(it, facts.fixedIn[it.id] ?? .unknown)
            // A fix of work that's here is about that work: no news. One not
            // started yet, or fixed upstream only, is still a duplicate.
            if it.id == finding.fixOf && (started(it.state) || w == "branch") { continue }
            let same = shared(tests, theirs)
            var common: [String] = []
            if same.isEmpty && isOpen(it) {
                let code = codes.isEmpty ? [] : codeNames(it.body)
                common = codes.filter { code.contains($0) }
                if common.count < 2 { common = [] }
            }
            let sameText = !plain.isEmpty && simplified(withoutNote(it.body)) == plain
            if same.isEmpty && common.isEmpty && !sameText {
                // Named in the spec but not what it's for: another item's.
                if !finding.tests.isEmpty && isOpen(it) {
                    let other = theirs.filter { hasWord(plain, bare($0)) }.map { bare($0) }
                    if !other.isEmpty { left.append("\(it.id) has \(other.joined(separator: ", "))") }
                }
                continue
            }
            for t in same where !covered.contains(t) { covered.append(t) }
            ids.append(it.id)
            if !hasWord(reason, it.id) { unanswered.append(it.id) }
            let what = !same.isEmpty ? "the same test, \(same.joined(separator: ", "))"
                : sameText ? "the same text" : "the same code, \(common.prefix(4).joined(separator: ", "))"
            // Its spec, not its title: what fails there, and why.
            var said = simplified(withoutNote(it.body))
            if said.count > 800 { said = String(said.prefix(800)) + "\u{2026}" }
            var o: [String: JSONValue] = ["id": .string(it.id), "title": .string(it.title), "state": .string(it.state.rawValue),
                                          "where": .string(w), "summary": .string(said)]
            if !it.fixOf.isEmpty { o["fix_of"] = .string(it.fixOf) }
            if !same.isEmpty { o["tests"] = .array(same.map { .string($0) }) }
            if !common.isEmpty { o["names"] = .array(common.map { .string($0) }) }
            related.append(.object(o))
            lines.append("- \(it.id)\(it.fixOf.isEmpty ? "" : ", a fix of \(it.fixOf)") (\(whereText(w, it, facts))): \(what).\n"
                + "  Its spec: \(said)\n  \(advice(w, facts))")
            short.append("\(it.id) (\(whereText(w, it, facts))): \(what)")
        }
        for c in facts.commits {
            let hash = String(c.commit.prefix(9))
            let named = shared(tests, c.tests)
            for t in named where !covered.contains(t) { covered.append(t) }
            var does: [String] = []
            if !named.isEmpty { does.append("names \(named.joined(separator: ", "))") }
            if !c.files.isEmpty { does.append("changes \(c.files.joined(separator: ", "))") }
            var o: [String: JSONValue] = ["commit": .string(c.commit), "subject": .string(c.subject)]
            if !named.isEmpty { o["tests"] = .array(named.map { .string($0) }) }
            if !c.files.isEmpty { o["files"] = .array(c.files.map { .string($0) }) }
            commits.append(.object(o))
            let line = "\(hash) \u{201C}\(c.subject)\u{201D}, on \(facts.target) and not on this branch, \(does.joined(separator: " and "))"
            lines.append("- \(line).\n  It may be fixed there: read git show \(hash), and test on \(facts.target) if you can.")
            short.append(line)
        }
        let fresh = tests.filter { !covered.contains($0) }

        var out = QueueFollowUpCheck()
        if !related.isEmpty { out.json["related"] = .array(related) }
        if !commits.isEmpty { out.json["commits"] = .array(commits) }
        if !lines.isEmpty && !fresh.isEmpty { out.json["new_tests"] = .array(fresh.map { .string($0) }) }
        if !facts.unchecked.isEmpty { out.json["unchecked"] = .array(facts.unchecked.map { .string($0) }) }

        let found = !lines.isEmpty
        // A reason answers for what it names: an item added since the finder
        // looked is new to it.
        out.held = found && (reason.isEmpty || !unanswered.isEmpty)
        if found {
            var m: [String] = []
            if out.held && !reason.isEmpty {
                m.append("Not added yet: your reason doesn't say about \(unanswered.joined(separator: ", ")), which may be the same.")
            } else {
                m.append("\(out.held ? "Not added yet: " : "")this may be known already.")
            }
            m += lines
            if !facts.unchecked.isEmpty { m.append("Not checked: \(facts.unchecked.joined(separator: "; ")).") }
            if out.held {
                let naming = ids.isEmpty ? "" : ", naming \(ids.joined(separator: " and "))"
                m.append("Compare the failing tests and their causes, not the titles. Then:")
                m.append("- all of it is known: add nothing, and say so in your report or sign-off, naming what has it.")
                if !fresh.isEmpty && !covered.isEmpty {
                    m.append("- part of it is: add the rest alone, with a spec for it only and --test \(fresh.joined(separator: ",")) "
                        + "(nothing found has \(fresh.count == 1 ? "it" : "them")).")
                }
                m.append("- it's another problem, or it fails with that fix in: the same command with --distinct \"<why>\"\(naming).")
                m.append("- you can't tell: the same command with --uncertain \"<what you saw, and why you can't tell>\"\(naming). "
                    + "It's added, with your reason, for the person to decide.")
            }
            out.message = m.joined(separator: "\n")
        }

        var note: [String] = []
        if !reason.isEmpty {
            note.append(finding.distinct.isEmpty ? "Unconfirmed, says who found it: \(reason)"
                : "Not a duplicate, says who found it: \(reason)")
        }
        for s in short { note.append("Compared with \(s)") }
        if !left.isEmpty { note.append("Leave these tests to the items that have them: \(left.joined(separator: "; "))") }
        if !facts.unchecked.isEmpty { note.append("Not checked: \(facts.unchecked.joined(separator: "; "))") }
        if !note.isEmpty {
            if !facts.targetCommit.isEmpty {
                note.append("As of \(facts.target) at \(facts.targetCommit.prefix(9)): confirm it still fails before changing code")
            }
            out.note = followUpNoteHeading + "\n\n- " + note.joined(separator: "\n- ") + "\n"
        }
        return out
    }
}
