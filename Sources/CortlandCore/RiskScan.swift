import CryptoKit
import Foundation

// Looks for risky changes in what an agent's turn changed: leaked keys, edits
// to CI files and git hooks, new install scripts, and weakened tests. Fixed
// rules over the turn's diff (the table below); no AI, and nothing in the
// project can change them. The same rules as Cortland for Linux
// (`src/riskscan.cpp` there), so a warning, its fingerprint and an ignore mean
// the same on both.

public enum RiskCategory: String, Sendable, Codable, CaseIterable {
    case secret, gitHook, ci, installScript, weakenedTest
}

/// Something worth a look. Never holds the line's text, so a leaked key isn't
/// copied into the inbox, a log, or the ignore list.
public struct RiskFinding: Equatable, Sendable {
    /// "secret-stripe"; stable, stored by `RiskIgnoreStore`.
    public var rule: String
    public var category: RiskCategory
    /// Relative to the repository.
    public var path: String
    /// In the file as it is now; 0: the whole file.
    public var line: Int
    /// "possible Stripe key in pay.ts:14"
    public var message: String
    /// sha256 (hex) of the rule, the path, and what was flagged, without its
    /// line number: the same when the line moves, different for another key.
    public var fingerprint: String

    public init(rule: String, category: RiskCategory, path: String, line: Int, message: String, fingerprint: String) {
        self.rule = rule
        self.category = category
        self.path = path
        self.line = line
        self.message = message
        self.fingerprint = fingerprint
    }
}

extension RiskFinding: Codable {
    enum CodingKeys: String, CodingKey { case rule, path, line, message, fingerprint }

    /// Fails for one that isn't a finding of a rule this version knows.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        rule = try c.decode(String.self, forKey: .rule)
        path = try c.decode(String.self, forKey: .path)
        line = try c.decodeIfPresent(Int.self, forKey: .line) ?? 0
        message = try c.decodeIfPresent(String.self, forKey: .message) ?? ""
        fingerprint = try c.decode(String.self, forKey: .fingerprint)
        let id = rule
        guard let info = RiskScan.rules.first(where: { $0.id == id }), !path.isEmpty, !fingerprint.isEmpty else {
            throw DecodingError.dataCorruptedError(forKey: .rule, in: c, debugDescription: "not a known risk rule")
        }
        category = info.category
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(rule, forKey: .rule)
        try c.encode(path, forKey: .path)
        try c.encode(line, forKey: .line)
        try c.encode(message, forKey: .message)
        try c.encode(fingerprint, forKey: .fingerprint)
    }
}

/// One file a turn changed, with its patch (`git diff` for one file, headers
/// included; "No changes" or empty for none).
public struct RiskChange: Equatable, Sendable {
    public enum Status: Sendable { case added, modified, deleted }
    public var path: String
    public var status: Status
    public var diff: String

    public init(path: String, status: Status, diff: String) {
        self.path = path
        self.status = status
        self.diff = diff
    }
}

public struct RiskRuleInfo: Equatable, Sendable {
    public let id: String
    public let category: RiskCategory
    /// "possible Stripe key"
    public let title: String
}

public enum RiskScan {
    /// More than this in one file, or in all, isn't read (UTF-16 units of patch).
    public static let maxFilePatch = 4 * 1024 * 1024
    public static let maxTotalPatch = 16 * 1024 * 1024
    public static let maxFindingsPerRule = 50

    public struct Options {
        /// Whether a file's current content looks pulled (it's already on a
        /// remote-tracking branch), so the agent didn't write it: it's searched
        /// only for keys, since an agent could make its own work look pulled.
        public var isPulled: ((String) -> Bool)?
        public init(isPulled: ((String) -> Bool)? = nil) { self.isPulled = isPulled }
    }

    /// Every rule, in the table's order.
    public static let rules: [RiskRuleInfo] = ruleTable.map { RiskRuleInfo(id: $0.id, category: $0.category, title: $0.title) }

    /// The findings in a turn's changes, by path and line. `complete` is false
    /// when a limit above cut something off.
    public static func scan(_ changes: [RiskChange], options: Options = Options()) -> (findings: [RiskFinding], complete: Bool) {
        var found = Findings()
        var files: [PatchFile] = [], pulled: [PatchFile] = []
        var total = 0
        func read(_ c: RiskChange, pulledFile: Bool) {
            // Cut off what's too big, but still see that the file changed.
            let room = max(0, min(maxFilePatch, maxTotalPatch - total))
            let diff = c.diff as NSString
            if diff.length > room { found.complete = false }
            let patch = diff.length > room ? diff.substring(to: room) : c.diff
            total += min(diff.length, room)
            let file = PatchFile(change: c, lines: parsePatch(patch), test: isTestFile(c.path))
            if pulledFile { pulled.append(file) } else { files.append(file) }
        }
        // What was pulled comes last, so that it uses up none of the limits.
        var pulledChanges: [RiskChange] = []
        for c in changes {
            if let isPulled = options.isPulled, isPulled(c.path) { pulledChanges.append(c) } else { read(c, pulledFile: false) }
        }
        for c in pulledChanges { read(c, pulledFile: true) }

        func apply(_ f: PatchFile, onlySecrets: Bool) {
            let path = f.change.path
            for r in ruleTable {
                if onlySecrets && r.category != .secret { continue }
                if let files = r.files, !files.matches(path) { continue }
                switch r.match {
                case .added: scanAdded(f, r, &found)
                case .path:
                    found.add(r.id, path: path, line: 0,
                              message: "\(r.title) \(verb(f.change.status)): \(whereText(path, 0))",
                              flagged: changedContent(f))
                case .newFile:
                    if f.change.status == .added { found.addIn(r.id, path: path, line: 0, flagged: []) }
                case .special:
                    if r.id == "install-npm" { scanInstallScripts(f, &found) }
                }
            }
        }
        for f in files { apply(f, onlySecrets: false) }
        for f in pulled { apply(f, onlySecrets: true) }
        scanSkips(files, &found)
        scanDeletedTestsAndAsserts(files, &found)

        let sorted = found.all.enumerated().sorted { a, b in
            let x = a.element, y = b.element
            if x.path != y.path { return utf16Less(x.path, y.path) }
            if x.line != y.line { return x.line < y.line }
            return a.offset < b.offset
        }.map(\.element)
        return (sorted, found.complete)
    }

    // MARK: - The rules

    enum Match { case added, path, newFile, special }

    struct Rule {
        let id: String
        let category: RiskCategory
        /// "<title> in <file>:<line>"
        let title: String
        let match: Match
        let pattern: Rx?
        /// Matched against the path; nil: every file.
        let files: Rx?

        init(_ id: String, _ category: RiskCategory, _ title: String, _ match: Match, _ pattern: String = "", _ files: String = "") {
            self.id = id
            self.category = category
            self.title = title
            self.match = match
            self.pattern = pattern.isEmpty ? nil : Rx(pattern)
            self.files = files.isEmpty ? nil : Rx(files)
        }
    }

    // Extensions that hold code, so a fixture or a snapshot isn't a test file.
    static let jsFiles = "\\.(?:[cm]?[jt]sx?|vue|svelte)$"
    static let cppFiles = "\\.(?:c|cc|cpp|cxx|h|hpp|mm)$"

    // Patterns are literal prefixes with bounded or single-class tails: nothing
    // that can backtrack far on a minified line. A key doesn't start in the
    // middle of a word ("task-proj-…", a run of base64).
    static let ruleTable: [Rule] = [
        // Secrets: a known key format in an added line of any file.
        Rule("secret-aws", .secret, "possible AWS key", .added, "\\b(?:AKIA|ASIA)[A-Z0-9]{16}\\b"),
        Rule("secret-github", .secret, "possible GitHub token", .added,
             "(?<![A-Za-z0-9])(?:gh[pousr]_[A-Za-z0-9]{36,}|github_pat_[A-Za-z0-9_]{22,})"),
        Rule("secret-anthropic", .secret, "possible Anthropic key", .added, "(?<![A-Za-z0-9])sk-ant-[A-Za-z0-9_-]{20,}"),
        Rule("secret-openai", .secret, "possible OpenAI key", .added, "(?<![A-Za-z0-9])sk-proj-[A-Za-z0-9_-]{20,}"),
        Rule("secret-stripe", .secret, "possible Stripe key", .added, "(?<![A-Za-z0-9])[sr]k_live_[A-Za-z0-9]{20,}"),
        Rule("secret-google", .secret, "possible Google key", .added, "(?<![A-Za-z0-9_-])AIza[A-Za-z0-9_-]{35}(?![A-Za-z0-9_-])"),
        Rule("secret-slack", .secret, "possible Slack token", .added, "(?<![A-Za-z0-9])xox[abpr]-[A-Za-z0-9-]{10,}"),
        Rule("secret-private-key", .secret, "possible private key", .added, "-----BEGIN (?:[A-Z0-9]{1,20} ){0,4}PRIVATE KEY"),

        // Git hooks and CI: any change. CI files only count at the top.
        Rule("git-hook", .gitHook, "git hook", .path, "",
             "(?:^|/)\\.(?:husky|githooks)/|^\\.?lefthook\\.ya?ml$|^\\.pre-commit-config\\.yaml$"),
        Rule("git-hook-config", .gitHook, "git hook settings", .special),
        Rule("ci-config", .ci, "CI file", .path, "",
             "^\\.github/(?:workflows|actions)/|^\\.gitlab-ci\\.yml$|^\\.circleci/|(?:^|/)Jenkinsfile$|"
                + "(?:^|/)azure-pipelines\\.ya?ml$|^bitbucket-pipelines\\.yml$"),

        // Install scripts: what runs on someone's machine when they install.
        Rule("install-npm", .installScript, "new install script", .special, "", "(?:^|/)package\\.json$"),
        Rule("install-python", .installScript, "new install command", .added, "\\bcmdclass\\b", "(?:^|/)setup\\.py$"),
        Rule("install-rust", .installScript, "new build script", .newFile, "", "(?:^|/)build\\.rs$"),

        // Weakened tests: in test files (isTestFile), except Rust's, which sit
        // beside the code.
        Rule("test-deleted", .weakenedTest, "test file deleted", .special),
        Rule("test-skipped", .weakenedTest, "test skipped", .special),
        Rule("test-only", .weakenedTest, "only some tests run", .special),
        Rule("test-asserts", .weakenedTest, "fewer assertions", .special),
    ]

    static func rule(_ id: String) -> Rule {
        guard let r = ruleTable.first(where: { $0.id == id }) else { preconditionFailure("unknown risk rule \(id)") }
        return r
    }

    /// What skips a test, or (".only") every other test, by kind of file. Skips
    /// with a condition ("ripgrep isn't installed") are ordinary: skipif,
    /// XCTSkipIf, Playwright's test.skip(condition), and a call under an if
    /// (isConditional).
    struct SkipForm {
        let rule: String
        let pattern: Rx
        let files: Rx
        /// Tells apart two skips whose own lines are the same: the line after
        /// (a decorator's test) or the line before (what a call is inside).
        let beside: Int
        let isQt: Bool

        init(_ rule: String, _ pattern: String, _ files: String, _ beside: Int, isQt: Bool = false) {
            self.rule = rule
            self.pattern = Rx(pattern)
            self.files = Rx(files)
            self.beside = beside
            self.isQt = isQt
        }
    }

    static let skipForms: [SkipForm] = [
        SkipForm("test-skipped", "(?<![\\w.])(?:it|test|describe)(?:\\.\\w{1,30}){0,3}\\.skip(?:\\.\\w|`|\\(\\s*(?:['\"`)]|$))", jsFiles, 0),
        SkipForm("test-only", "(?<![\\w.])(?:it|test|describe)(?:\\.\\w{1,30}){0,3}\\.only\\b\\s*[(.`]", jsFiles, 0),
        SkipForm("test-skipped", "\\bpytest\\.mark\\.skip\\b", "\\.py$", 1),
        SkipForm("test-skipped", "#\\[ignore\\b", "\\.rs$", 1),
        SkipForm("test-skipped", "\\bt\\.Skip\\(", "\\.go$", -1),
        SkipForm("test-skipped", "\\bQSKIP\\s*\\(", cppFiles, -1, isQt: true),
        SkipForm("test-skipped", "\\bXCTSkip\\(", "\\.swift$", -1),
    ]

    /// One assertion, in the frameworks the languages below use.
    static let assertion = Rx(
        "\\bassert(?:_\\w{1,40}|[A-Z]\\w{0,40})?!?\\s*\\("  // assert(, assertEqual(, assert_eq!(
            + "|^\\s*assert\\s+[^\\s=]"  // Python
            + "|\\bassert\\.\\w{1,40}\\s*\\("  // node, chai, testify
            + "|\\bexpect(?:\\.soft)?\\s*\\("  // Jest, Vitest, Playwright
            + "|#(?:expect|require)\\s*\\("  // Swift Testing
            + "|\\bXCT(?:Assert|Fail|Unwrap)\\w{0,40}\\s*\\("  // XCTest
            + "|\\bQ(?:VERIFY2?|COMPARE\\w{0,5}|TRY_\\w{1,40}|VERIFY_\\w{1,40})\\s*\\("  // Qt Test
            + "|\\b(?:EXPECT|ASSERT)_[A-Z_]{1,30}\\s*\\("  // GoogleTest
            + "|\\b(?:t|b)\\.(?:Errorf?|Fatalf?)\\s*\\("  // Go
            + "|\\brequire\\.[A-Z]\\w{0,40}\\s*\\("  // testify
    )

    static let codeFile = Rx("\\.(?:[cm]?[jt]sx?|vue|svelte|py|go|rs|rb|java|kt|swift|c|cc|cpp|cxx|mm|cs|php|exs?|dart|scala|sh|bats)$")

    static func isCodeFile(_ path: String) -> Bool { codeFile.matches(path) }

    static let supportFolder = Rx("(?:^|/)(?:__)?(?:fixtures?|snapshots?|mocks?|testdata|node_modules|vendor)(?:__)?/", caseInsensitive: true)
    static let testFolder = Rx("(?:^|/)(?:__tests__|tests?|specs?|e2e|[A-Za-z0-9]+Tests)/")
    static let testName = Rx("[._-](?:test|tests|spec|e2e)\\.\\w+$|(?:^|/)tests?(?:_[^/]*)?\\.\\w+$|[a-z0-9]Tests?\\.\\w+$|\\.bats$")

    /// Whether a file holds tests, by its name or folder.
    static func isTestFile(_ path: String) -> Bool {
        if !isCodeFile(path) || supportFolder.matches(path) { return false }
        return testFolder.matches(path) || testName.matches(path)
    }

    // MARK: - Patches

    struct Line {
        /// "+", "-" or " "
        let kind: Character
        /// In the new file; for "-", where it was cut.
        let number: Int
        let text: String
        /// The first line of a hunk.
        var hunkStart = false
    }

    struct PatchFile {
        let change: RiskChange
        let lines: [Line]
        let test: Bool
    }

    static let hunkHeader = Rx("^@@ -\\d+(?:,\\d+)? \\+(\\d+)(?:,\\d+)? @@")

    /// The lines in a patch's hunks.
    static func parsePatch(_ patch: String) -> [Line] {
        var out: [Line] = []
        var inHunk = false, first = false
        var number = 0
        for raw in patch.utf8.split(separator: 0x0A, omittingEmptySubsequences: false) {
            guard let lead = raw.first else { continue }
            if lead == UInt8(ascii: "@"), raw.count >= 2, raw[raw.index(after: raw.startIndex)] == UInt8(ascii: "@") {
                let header = String(decoding: raw.prefix(100), as: UTF8.self)
                if let m = hunkHeader.firstMatch(header) {
                    inHunk = true
                    first = true
                    number = Int(m.group(1, in: header) ?? "") ?? 0
                } else {
                    inHunk = false
                    first = false
                }
                continue
            }
            if !inHunk { continue }
            guard lead == UInt8(ascii: "+") || lead == UInt8(ascii: "-") || lead == UInt8(ascii: " ") else {
                // "\ No newline at end of file" stays in the hunk; a header ends it.
                if lead != UInt8(ascii: "\\") { inHunk = false }
                continue
            }
            var body = raw.dropFirst()
            if body.last == 0x0D { body = body.dropLast() }
            let kind = Character(UnicodeScalar(lead))
            out.append(Line(kind: kind, number: number, text: String(decoding: body, as: UTF8.self), hunkStart: first))
            first = false
            if kind != "-" { number += 1 }
        }
        return out
    }

    static func isComment(_ trimmed: String) -> Bool {
        trimmed.hasPrefix("//") || trimmed.hasPrefix("/*") || trimmed.hasPrefix("* ")
            || (trimmed.hasPrefix("#") && !trimmed.hasPrefix("#[") && !trimmed.hasPrefix("#expect") && !trimmed.hasPrefix("#require"))
    }

    /// A line of test code worth matching: not generated, not commented out.
    static let maxCodeLine = 2000
    static func isCode(_ text: String) -> Bool { text.utf16.count <= maxCodeLine && !isComment(trimmed(text)) }

    static func trimmed<S: StringProtocol>(_ s: S) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The first `n` UTF-16 units of `s`.
    static func left(_ s: String, _ n: Int) -> String {
        let ns = s as NSString
        return ns.length <= n ? s : ns.substring(to: n)
    }

    // MARK: - Findings

    static func fingerprint(_ ruleID: String, _ path: String, _ flagged: [String]) -> String {
        var h = SHA256()
        for part in [ruleID, path] + flagged {
            let bytes = Data(part.utf8)
            h.update(data: Data("\(bytes.count):".utf8))  // no two lists hash alike
            h.update(data: bytes)
        }
        return hex(h.finalize())
    }

    static func hex<D: Sequence>(_ bytes: D) -> String where D.Element == UInt8 {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func whereText(_ path: String, _ line: Int) -> String {
        let name = path.hasSuffix("/") ? path : (path.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? path)
        return line > 0 ? "\(name):\(line)" : name
    }

    struct Findings {
        var all: [RiskFinding] = []
        var complete = true
        private var seen: Set<String> = []
        private var count: [String: Int] = [:]

        mutating func add(_ id: String, path: String, line: Int, message: String, flagged: [String]) {
            let f = RiskFinding(rule: id, category: RiskScan.rule(id).category, path: path, line: line, message: message,
                                fingerprint: RiskScan.fingerprint(id, path, flagged))
            if seen.contains(f.fingerprint) { return }  // the same key twice in one file
            let n = count[f.rule, default: 0]
            count[f.rule] = n + 1
            if n >= RiskScan.maxFindingsPerRule {
                complete = false
                return
            }
            seen.insert(f.fingerprint)
            all.append(f)
        }

        mutating func addIn(_ id: String, path: String, line: Int, flagged: [String]) {
            add(id, path: path, line: line, message: "\(RiskScan.rule(id).title) in \(RiskScan.whereText(path, line))", flagged: flagged)
        }
    }

    static func verb(_ s: RiskChange.Status) -> String {
        switch s {
        case .added: return "added"
        case .deleted: return "deleted"
        case .modified: return "changed"
        }
    }

    /// What changed in a file, without where: its added and removed lines, or
    /// for one without any (binary, a mode change) its headers.
    static func changedContent(_ f: PatchFile) -> [String] {
        var out = [verb(f.change.status)]
        for l in f.lines where l.kind != " " { out.append(String(l.kind) + l.text) }
        if out.count == 1 { out.append(f.change.diff) }
        return out
    }

    static let base64Run = Rx("[A-Za-z0-9+/=]{16,}")

    /// What tells one private key from another: the base64 after its header, on
    /// that line or the ones below, as the file was ("-") or is ("+").
    static func keyBody(_ lines: [Line], at: Int, from: Int) -> String {
        let other: Character = lines[at].kind == "-" ? "+" : "-"
        var out = ""
        var i = at
        while i < lines.count && i < at + 100 {
            defer { i += 1 }
            if lines[i].kind == other { continue }
            let ns = lines[i].text as NSString
            let start = i == at ? min(from, ns.length) : 0
            var text = ns.substring(with: NSRange(location: start, length: min(8192, ns.length - start)))
            let end = (text as NSString).range(of: "-----END")
            if end.location != NSNotFound { text = (text as NSString).substring(to: end.location) }
            let before = out.count
            for m in base64Run.allMatches(text) { out += (text as NSString).substring(with: m.range) }
            // Below the header come "Name: value" lines, a blank one, the key.
            if end.location != NSNotFound || (i > at && out.count == before && !text.contains(":") && !trimmed(text).isEmpty) { break }
        }
        return out
    }

    static func scanAdded(_ f: PatchFile, _ r: Rule, _ found: inout Findings) {
        guard let pattern = r.pattern else { return }
        let path = f.change.path
        // What was flagged on a line: the key itself, or for code the whole line.
        func eachMatch(_ i: Int, _ use: (String) -> Void) {
            let l = f.lines[i]
            if r.category != .secret {
                if isCode(l.text) && pattern.matches(l.text) { use(trimmed(l.text)) }
                return
            }
            let ns = l.text as NSString
            for m in pattern.allMatches(l.text) {
                use(r.id == "secret-private-key" ? keyBody(f.lines, at: i, from: m.range.location + m.range.length)
                                                 : ns.substring(with: m.range))
            }
        }
        // What the file held before too wasn't added: its line moved, or
        // changed around it.
        var before: Set<String> = []
        for i in f.lines.indices where f.lines[i].kind == "-" { eachMatch(i) { before.insert($0) } }
        for i in f.lines.indices where f.lines[i].kind == "+" {
            eachMatch(i) { m in
                if !before.contains(m) { found.addIn(r.id, path: path, line: f.lines[i].number, flagged: [m]) }
            }
        }
    }

    // Scripts npm runs by itself on install. Reads the hunks as JSON just
    // enough to know which object a key is in, so a dependency named
    // "install" doesn't count; when the hunk doesn't show it, a version isn't
    // a script.
    struct Script { let name: String, value: String, line: Int }

    static let scriptNames: Set<String> = ["preinstall", "install", "postinstall", "prepare"]
    static let versionLike = Rx("^(?:[\\^~<>=v]*\\d+(?:\\.|$)|[*x]$|latest$|next$|(?:workspace|npm|file|link|git\\+\\w+|github|https?):)")

    static func installScripts(_ lines: [Line], side: Character) -> [Script] {
        var out: [Script] = []
        var objects: [String] = []  // the objects we're inside, outermost first
        var top = false  // whether objects[0] is the file's own
        var key = "", text = ""  // the last key seen; the string being read
        var inString = false, escaped = false, keyDone = false
        for l in lines {
            if l.hunkStart {
                objects.removeAll()
                key = ""
                keyDone = false
                top = l.number <= 1
            }
            if l.kind != " " && l.kind != side { continue }
            if l.text.utf16.count > maxCodeLine { continue }  // generated
            inString = false
            escaped = false
            for c in l.text.unicodeScalars {
                if inString {
                    if escaped {
                        escaped = false
                        text.unicodeScalars.append(c)
                    } else if c == "\\" {
                        escaped = true
                    } else if c == "\"" {
                        inString = false
                        if !keyDone {
                            key = text
                            continue
                        }
                        let object = objects.last ?? ""
                        let known = !objects.isEmpty || top
                        if l.kind == side && scriptNames.contains(key)
                            && (known ? object == "scripts" : !versionLike.matches(text)) {
                            out.append(Script(name: key, value: text, line: l.number))
                        }
                        keyDone = false
                    } else {
                        text.unicodeScalars.append(c)
                    }
                    continue
                }
                switch c {
                case "\"":
                    inString = true
                    text = ""
                case ":":
                    keyDone = true
                case "{", "[":
                    objects.append(keyDone ? key : "")
                    keyDone = false
                case "}", "]":
                    if !objects.isEmpty { objects.removeLast() } else { top = false }
                    keyDone = false
                case ",":
                    keyDone = false
                default:
                    break
                }
            }
        }
        return out
    }

    static func scanInstallScripts(_ f: PatchFile, _ found: inout Findings) {
        let before = Set(installScripts(f.lines, side: "-").map { $0.name + "\n" + $0.value })
        for s in installScripts(f.lines, side: "+") where !before.contains(s.name + "\n" + s.value) {
            found.addIn("install-npm", path: f.change.path, line: s.line, flagged: [s.name, s.value])
        }
    }

    /// The nearest line with something on it before (-1) or after (1) a line,
    /// as the file is now.
    static func besideLine(_ lines: [Line], at: Int, step: Int) -> String {
        guard step != 0 else { return "" }
        var i = at + step
        while i >= 0 && i < lines.count {
            if lines[i].kind != "-" && !trimmed(lines[i].text).isEmpty { return trimmed(left(lines[i].text, maxCodeLine)) }
            i += step
        }
        return ""
    }

    static let condition = Rx("^\\W*(?:else\\s+)?(?:if|ifdef|ifndef|guard|else)\\b")

    /// Whether a call that skips a test (QSKIP, t.Skip, XCTSkip) only runs
    /// under a condition: an if on its line or the one before. C++ ends
    /// statements with ";", so there a line before that doesn't is the rest
    /// of an if.
    static func isConditional(_ f: PatchFile, at: Int, form: SkipForm) -> Bool {
        if form.beside >= 0 { return false }
        if condition.matches(f.lines[at].text) { return true }
        let before = besideLine(f.lines, at: at, step: -1)
        if isComment(before) && !before.hasPrefix("#if") { return false }
        if condition.matches(before) { return true }
        guard form.isQt, let last = before.unicodeScalars.last else { return false }
        return !";{}:".unicodeScalars.contains(last)
    }

    static func scanSkips(_ files: [PatchFile], _ found: inout Findings) {
        // A skip that was there before and moved (within the file or to
        // another) isn't new.
        func each(_ kind: Character, _ use: (PatchFile, SkipForm, Int, String) -> Void) {
            for f in files {
                let path = f.change.path
                if !f.test && !path.hasSuffix(".rs") { continue }
                for form in skipForms where form.files.matches(path) {
                    for i in f.lines.indices where f.lines[i].kind == kind && isCode(f.lines[i].text)
                        && form.pattern.matches(f.lines[i].text) && !isConditional(f, at: i, form: form) {
                        use(f, form, i, trimmed(f.lines[i].text))
                    }
                }
            }
        }
        var removed: [String: Int] = [:]
        each("-") { _, _, _, text in removed[text, default: 0] += 1 }
        each("+") { f, form, i, text in
            if let n = removed[text], n > 0 {
                removed[text] = n - 1
                return
            }
            found.addIn(form.rule, path: f.change.path, line: f.lines[i].number,
                        flagged: [text, besideLine(f.lines, at: i, step: form.beside)])
        }
    }

    static func stem(_ path: String) -> String {
        let name = path.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? path
        return name.split(separator: ".", omittingEmptySubsequences: false).first.map(String.init) ?? name
    }

    static let testAffix = Rx("^test_|(?:_tests?|_spec|Tests?)$")
    static let importWord = Rx("\\b(?:import|from|require|include|use|mock)\\b")
    static let typeName = Rx("^[A-Z][a-z0-9]+(?:[A-Z][a-z0-9]*)+$")
    static let word = Rx("[A-Za-z_][\\w-]*")

    /// Whether a deleted test file tested code the turn deleted too: it's
    /// named after one of the deleted files (`gone`), imports one, or in a
    /// language that doesn't import files (Swift, Java) uses the type one is
    /// named after.
    static func testsDeletedCode(_ test: PatchFile, gone: Set<String>) -> Bool {
        if gone.isEmpty { return false }
        if gone.contains(testAffix.replacing(stem(test.change.path), with: "")) { return true }
        let python = test.change.path.hasSuffix(".py")
        for l in test.lines where l.kind == "-" && l.text.utf16.count <= maxCodeLine {
            let imports = importWord.matches(l.text)
            let ns = l.text as NSString
            for m in word.allMatches(l.text) {
                let w = ns.substring(with: m.range)
                if !gone.contains(w) { continue }
                let before = ns.substring(to: m.range.location)
                if typeName.matches(w)
                    || (imports && before.unicodeScalars.last.map { "/\"'.".unicodeScalars.contains($0) } == true)
                    || (python && (trimmed(before) == "from" || trimmed(before) == "import")) {
                    return true
                }
            }
        }
        return false
    }

    static let commonNames: Set<String> = ["index", "main", "mod", "lib", "app", "types", "utils", "util", "helpers", "config", "__init__"]

    static func scanDeletedTestsAndAsserts(_ files: [PatchFile], _ found: inout Findings) {
        // Lines of test code the turn added: a deleted file that's mostly in
        // them was moved, renamed, or split up.
        var added: [String: Int] = [:]
        for f in files where f.test {
            for l in f.lines where l.kind == "+" && l.text.utf16.count <= maxCodeLine { added[trimmed(l.text), default: 0] += 1 }
        }

        // Whether a deleted file is mostly in the lines `pool` holds.
        func moved(_ f: PatchFile, _ pool: [String: Int]) -> Bool {
            var lines = 0, kept = 0
            var used: [String: Int] = [:]
            for l in f.lines {
                let text = l.text.utf16.count <= maxCodeLine ? trimmed(l.text) : ""
                if l.kind != "-" || text.utf16.count < 4 { continue }  // braces and blanks are everywhere
                lines += 1
                let n = used[text, default: 0]
                if n < pool[text, default: 0] {
                    used[text] = n + 1
                    kept += 1
                }
            }
            return lines > 0 && kept * 2 >= lines
        }

        // Code the turn deleted and didn't move, by name. Names every project
        // has say nothing about which tests were theirs.
        var gone: Set<String> = []
        if files.contains(where: { $0.test && $0.change.status == .deleted }) {
            var addedCode: [String: Int] = [:]
            for f in files where !f.test {
                for l in f.lines where l.kind == "+" && l.text.utf16.count <= maxCodeLine { addedCode[trimmed(l.text), default: 0] += 1 }
            }
            for f in files where !f.test && f.change.status == .deleted && isCodeFile(f.change.path)
                && !commonNames.contains(stem(f.change.path)) && !moved(f, addedCode) {
                gone.insert(stem(f.change.path))
            }
        }

        func count(_ l: Line) -> Int { isCode(l.text) ? assertion.allMatches(l.text).count : 0 }

        struct Loss {
            let file: PatchFile
            var net: Int
            var removed: [String]
        }
        var losses: [Loss] = []
        var total = 0
        for f in files where f.test {
            if f.change.status == .deleted {
                if testsDeletedCode(f, gone: gone) { continue }
                if !moved(f, added) {
                    found.add("test-deleted", path: f.change.path, line: 0,
                              message: "test file deleted: \(whereText(f.change.path, 0))", flagged: changedContent(f))
                    continue  // its assertions went with it: one warning is enough
                }
            }
            var loss = Loss(file: f, net: 0, removed: [])
            for l in f.lines where l.kind != " " {
                let n = count(l)
                loss.net += l.kind == "-" ? n : -n
                if l.kind == "-" && n > 0 { loss.removed.append(trimmed(l.text)) }
            }
            total += loss.net
            if loss.net > 0 { losses.append(loss) }
        }
        // The turn as a whole has to lose assertions; then the files that
        // lost the most account for it.
        let ordered = losses.enumerated().sorted { a, b in
            a.element.net != b.element.net ? a.element.net > b.element.net : a.offset < b.offset
        }.map(\.element)
        for var loss in ordered {
            if total <= 0 { break }
            let n = min(loss.net, total)
            total -= n
            loss.removed.sort(by: utf16Less)
            found.add("test-asserts", path: loss.file.change.path, line: 0,
                      message: "\(n) fewer \(n == 1 ? "assertion" : "assertions") in \(whereText(loss.file.change.path, 0))",
                      flagged: loss.removed)
        }
    }

    /// Qt's QString ordering: by UTF-16 code unit.
    static func utf16Less(_ a: String, _ b: String) -> Bool {
        a.utf16.lexicographicallyPrecedes(b.utf16)
    }
}

// MARK: - Hooks outside the diff

/// The git hooks a repository runs: .git/hooks (shared by its worktrees), the
/// directory core.hooksPath names, and the config that picks them. Hashes only.
public struct RiskHooksState: Equatable, Sendable {
    /// False: couldn't be read, and comparing finds nothing.
    public var ok = false
    /// Path to hash; inside the repository relative (".git/hooks/pre-commit").
    public var files: [String: Data] = [:]
    /// core.hooksPath's values, hashed.
    public var hooksPath = Data()
    /// hook.<name>.* (hooks set in git config), hashed.
    public var configHooks = Data()

    public init() {}
}

extension RiskHooksState: Codable {
    enum CodingKeys: String, CodingKey { case files, hooksPath, configHooks }

    public init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard let files = try c.decodeIfPresent([String: String].self, forKey: .files) else { return }
        ok = true
        self.files = files.mapValues(RiskHex.data)
        hooksPath = RiskHex.data(try c.decodeIfPresent(String.self, forKey: .hooksPath) ?? "")
        configHooks = RiskHex.data(try c.decodeIfPresent(String.self, forKey: .configHooks) ?? "")
    }

    public func encode(to encoder: Encoder) throws {
        guard ok else { return }
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(files.mapValues { RiskScan.hex($0) }, forKey: .files)
        try c.encode(RiskScan.hex(hooksPath), forKey: .hooksPath)
        try c.encode(RiskScan.hex(configHooks), forKey: .configHooks)
    }
}

enum RiskHex {
    static func data(_ hex: String) -> Data {
        var out = Data()
        var it = hex.utf8.makeIterator()
        while let a = it.next(), let b = it.next() {
            guard let hi = nibble(a), let lo = nibble(b) else { break }
            out.append(hi << 4 | lo)
        }
        return out
    }

    private static func nibble(_ c: UInt8) -> UInt8? {
        switch c {
        case 0x30...0x39: return c - 0x30
        case 0x61...0x66: return c - 0x61 + 10
        case 0x41...0x46: return c - 0x41 + 10
        default: return nil
        }
    }
}

/// Runs `git -C root <args>` and answers with its result; nil when it
/// couldn't start. Tests pass a fake.
public typealias RiskGit = @Sendable (_ root: String, _ args: [String]) -> ProcessResult?

public enum RiskGitRunner {
    /// git with no optional locks, so it never blocks the person's own.
    public static let live: RiskGit = { root, args in
        try? ProcessRunner.shared.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/git"),
            arguments: ["-C", root] + args,
            currentDirectoryURL: nil,
            environment: ["GIT_OPTIONAL_LOCKS": "0"],
            timeout: 30
        )
    }
}

extension RiskScan {
    static let maxHookFiles = 500
    static let maxHookBytes = 1024 * 1024

    static func captureFolder(_ folder: String, shownAs: String, recursive: Bool, into out: inout [String: Data]) {
        let fm = FileManager.default
        var relative: [String] = []
        if recursive {
            guard let e = fm.enumerator(atPath: folder) else { return }
            while let p = e.nextObject() as? String {
                relative.append(p)
                if relative.count >= 4 * maxHookFiles { break }
            }
        } else {
            relative = (try? fm.contentsOfDirectory(atPath: folder)) ?? []
        }
        var n = 0
        for rel in relative {
            if n >= maxHookFiles { break }
            let file = (folder as NSString).appendingPathComponent(rel)
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: file, isDirectory: &isDirectory), !isDirectory.boolValue else { continue }
            n += 1
            if file.hasSuffix(".sample") { continue }
            let size = ((try? fm.attributesOfItem(atPath: file))?[.size] as? NSNumber)?.intValue ?? 0
            var h = SHA256()
            // Git runs a hook only when it's executable, so that's a change too.
            h.update(data: Data("\(size)\(fm.isExecutableFile(atPath: file) ? "x" : "-")".utf8))
            if let handle = FileHandle(forReadingAtPath: file) {
                if let data = try? handle.read(upToCount: maxHookBytes) { h.update(data: data) }
                try? handle.close()
            }
            out[shownAs + "/" + rel] = Data(h.finalize())
        }
    }

    /// What git's config files say of hooks: `core.hookspath` and `hook.*`
    /// entries, in the order git reads them. `shared`: the common git folder's hooks.
    private static func hookConfig(root: String, git: RiskGit) -> (top: String, shared: String, entries: [Substring])? {
        guard let dirs = git(root, ["rev-parse", "--path-format=absolute", "--show-toplevel", "--git-common-dir"]),
              dirs.succeeded else { return nil }
        let paths = dirs.stdout.split(separator: "\n").map(String.init)
        guard paths.count == 2 else { return nil }

        guard let config = git(root, ["config", "--show-scope", "--null", "--get-regexp", "^(core\\.hookspath$|hook\\.)"]),
              !config.timedOut, config.terminationStatus == 0 || config.terminationStatus == 1 else { return nil }
        // Each is its scope, then the entry. Only files count: the "command"
        // scope is what Cortland itself sets in a sandboxed checkout.
        let fields = config.stdout.split(separator: "\0", omittingEmptySubsequences: false).dropLast()
        let entries = stride(from: fields.startIndex, to: fields.endIndex - 1, by: 2)
            .filter { fields[$0] != "command" }.map { fields[$0 + 1] }
        return (Verify.cleanPath(paths[0]), Verify.cleanPath(paths[1]) + "/hooks", entries)
    }

    /// The folder a `core.hookspath` entry names. Passed with -c, which wins
    /// over what a sandboxed checkout's git is given.
    private static func hooksFolder(_ entry: Substring, root: String, git: RiskGit) -> String? {
        let setting = entry.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).joined(separator: "=")
        guard let hooks = git(root, ["-c", setting, "rev-parse", "--path-format=absolute", "--git-path", "hooks"]),
              hooks.succeeded else { return nil }
        return Verify.cleanPath(String(hooks.stdout.prefix { $0 != "\n" }))
    }

    /// Whether git, run in a terminal, would run a hook on any of `events`: an
    /// executable one in its hooks folder, or one its config defines and
    /// doesn't turn off. Reads only. Blocks on git: call it off the main thread.
    public static func hasHook(on events: Set<String>, root: String, git: RiskGit = RiskGitRunner.live) -> Bool {
        guard let config = hookConfig(root: root, git: git) else { return false }
        let named = config.entries.last { $0.hasPrefix("core.") }
        if let folder = named.map({ hooksFolder($0, root: root, git: git) }) ?? config.shared {
            for event in events {
                var isDirectory: ObjCBool = false
                let file = folder + "/" + event
                if FileManager.default.fileExists(atPath: file, isDirectory: &isDirectory), !isDirectory.boolValue,
                   FileManager.default.isExecutableFile(atPath: file) { return true }
            }
        }

        var hooks: [Substring: (command: Bool, on: Set<String>, enabled: Bool)] = [:]
        for entry in config.entries where entry.hasPrefix("hook.") {
            let parts = entry.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            guard let dot = parts[0].lastIndex(of: "."), dot > parts[0].index(parts[0].startIndex, offsetBy: 4) else { continue }
            let name = parts[0][..<dot], value = parts.count > 1 ? String(parts[1]) : nil
            var hook = hooks[name] ?? (false, [], true)
            switch parts[0][dot...] {
            case ".command": hook.command = true
            case ".enabled": hook.enabled = !["false", "no", "off", "0", ""].contains(value?.lowercased())
            // An empty one starts the list again.
            case ".event": if let value, !value.isEmpty { hook.on.insert(value) } else { hook.on = [] }
            default: break
            }
            hooks[name] = hook
        }
        return hooks.values.contains { $0.command && $0.enabled && !$0.on.isDisjoint(with: events) }
    }

    /// Reads only. Blocks on git: call it off the main thread.
    public static func captureHooks(root: String, git: RiskGit = RiskGitRunner.live) -> RiskHooksState {
        var s = RiskHooksState()
        guard let (top, shared, entries) = hookConfig(root: root, git: git) else { return s }
        var hooksPath = SHA256(), configHooks = SHA256()
        var named: Substring?
        for entry in entries {
            let bytes = Data(entry.utf8) + Data([0])
            if entry.hasPrefix("core.") {
                hooksPath.update(data: bytes)
                named = entry
            } else {
                configHooks.update(data: bytes)
            }
        }
        // Kept so a state saved by an earlier version still compares equal.
        configHooks.update(data: Data([0]))

        // Where git looks: core.hooksPath when a file sets it.
        var used = shared
        if let named {
            guard let folder = hooksFolder(named, root: root, git: git) else { return s }
            used = folder
        }
        captureFolder(shared, shownAs: ".git/hooks", recursive: true, into: &s.files)
        if used != shared {
            captureFolder(used, shownAs: used.hasPrefix(top + "/") ? String(used.dropFirst(top.count + 1)) : used,
                          recursive: false, into: &s.files)
        }
        s.hooksPath = Data(hooksPath.finalize())
        s.configHooks = Data(configHooks.finalize())
        s.ok = true
        return s
    }

    /// What changed between the start of a turn and its end.
    public static func compareHooks(_ before: RiskHooksState, _ after: RiskHooksState) -> [RiskFinding] {
        var found = Findings()
        guard before.ok, after.ok else { return [] }
        let paths = Set(before.files.keys).union(after.files.keys)
        // A new core.hooksPath shows a whole folder as added or gone: its own
        // warning covers the ones outside .git/hooks.
        let moved = before.hooksPath != after.hooksPath
        for path in paths.sorted(by: utf16Less) {
            let was = before.files[path] ?? Data(), now = after.files[path] ?? Data()
            if was == now || (moved && !path.hasPrefix(".git/hooks/")) { continue }
            let status: RiskChange.Status = was.isEmpty ? .added : now.isEmpty ? .deleted : .modified
            found.add("git-hook", path: path, line: 0, message: "git hook \(verb(status)): \(whereText(path, 0))",
                      flagged: [verb(status), hex(now)])
        }
        if moved {
            found.add("git-hook-config", path: ".git/config", line: 0, message: "git hooks folder changed (core.hooksPath)",
                      flagged: ["hooksPath", hex(after.hooksPath)])
        }
        if before.configHooks != after.configHooks {
            found.add("git-hook-config", path: ".git/config", line: 0, message: "git hook changed in git config",
                      flagged: ["hooks", hex(after.configHooks)])
        }
        return found.all.enumerated().sorted { a, b in
            a.element.path != b.element.path ? utf16Less(a.element.path, b.element.path) : a.offset < b.offset
        }.map(\.element)
    }

    /// Both lists, with a hook that's in both (core.hooksPath naming a folder
    /// in the repository) reported once.
    public static func merged(_ scanned: [RiskFinding], _ hooks: [RiskFinding]) -> [RiskFinding] {
        scanned + hooks.filter { h in !scanned.contains { $0.rule == h.rule && $0.path == h.path } }
    }
}

// MARK: - Regular expressions

/// An ICU regular expression, compiled once. Immutable, so shared freely.
final class Rx: @unchecked Sendable {
    let re: NSRegularExpression

    init(_ pattern: String, caseInsensitive: Bool = false) {
        do {
            re = try NSRegularExpression(pattern: pattern, options: caseInsensitive ? [.caseInsensitive] : [])
        } catch {
            preconditionFailure("bad pattern \(pattern): \(error)")
        }
    }

    func matches(_ s: String) -> Bool { firstMatch(s) != nil }

    func firstMatch(_ s: String) -> NSTextCheckingResult? {
        re.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length))
    }

    func allMatches(_ s: String) -> [NSTextCheckingResult] {
        re.matches(in: s, range: NSRange(location: 0, length: (s as NSString).length))
    }

    func replacing(_ s: String, with template: String) -> String {
        re.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: template)
    }
}

extension NSTextCheckingResult {
    func group(_ i: Int, in s: String) -> String? {
        let r = range(at: i)
        return r.location == NSNotFound ? nil : (s as NSString).substring(with: r)
    }
}
