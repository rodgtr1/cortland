import CortlandDaemonProtocol
import Foundation

// Proof: what an agent shows to say its work works, and how loudly Cortland
// shows it. As cortland-linux's src/proof.{h,cpp} (docs/protocol.md, "proof").
//
// The agent sends it with `cortland-ctl proof`, as JSON on stdin:
//   {
//     "summary": "Fixed the RSS dates",
//     "parts": [
//       {"asked": "dates in RFC 822", "kind": "command", "run": "./feed show 1",
//        "expect": {"contains": ["Tue, 01 Dec 2026"]}},
//       {"asked": "keep old links working", "proof": "", "kind": "note"}
//     ],
//     "want": "card"
//   }
// `summary` is one sentence. `parts` lists every part of the request in the
// person's words, each with how it is shown to work; `proof` is "" for a
// part the agent couldn't prove. `kind` is "test", "command", "note" or
// "screenshot" ("note" when left out).
// A "command" part may carry `"run": "<shell command>"`: Cortland runs it
// itself in the agent's checkout, after its checks, and puts its output on the
// card; a `result` the agent sends is ignored. With `"expect": {"exit": 0,
// "contains": [...], "lacks": [...]}` Cortland also judges what came out. A
// "screenshot" part may carry `"steps"`, a short list of what to do in a
// browser (parseSteps). Cortland starts the site (`[proof] serve`, answering
// at `[proof] url`), drives a headless Chromium-family browser through them
// (ProofSite) and puts the screenshots on the card.
// `want` is optional and only "card": the agent asks for a full card.
// Other keys are ignored, so later versions can add some.
//
// Three things are kept apart: where a part's proof comes from (the agent's
// words, or what Cortland ran), what came of running it (Ran), and the
// judgment (evidence()): only an expected result Cortland checked itself and
// that held makes a part "verified".
//
// Cortland, not the agent, decides the level: nothing (no files changed), an
// inbox line (the default), or a full card when an interface file changed,
// the repository's `[proof]` says so, the request asked for proof, the risky
// change alarm flagged the change, or the agent asked. The agent can raise
// the level, never lower it.

public typealias JSONObject = [String: JSONValue]

public enum Proof {
    // MARK: - Types

    /// One step of a screenshot part (parseSteps).
    public struct Step: Equatable, Sendable {
        /// open, click, type, wait, shot, reload, expect, gone
        public var action: String
        /// open: a path on the site; click, wait, expect, gone: a selector;
        /// type: the text; shot: the caption
        public var value: String
        /// type: the field's selector (empty: where the focus is)
        public var into: String = ""
        /// wait: milliseconds, when it's a number rather than a selector
        public var ms: Int = -1
        /// expect: its text contains this
        public var text: String?
        /// expect: a form field's value is exactly this (JSON "value")
        public var field: String?

        public init(action: String, value: String = "", into: String = "", ms: Int = -1, text: String? = nil,
                    field: String? = nil) {
            self.action = action
            self.value = value
            self.into = into
            self.ms = ms
            self.text = text
            self.field = field
        }
    }

    /// A screenshot Cortland took, saved as a PNG.
    public struct Shot: Equatable, Sendable {
        public var label: String
        public var path: String
        /// Taken when a step failed, of the page as it was.
        public var failure = false

        public init(label: String, path: String, failure: Bool = false) {
            self.label = label
            self.path = path
            self.failure = failure
        }
    }

    /// What came of running a command part's `run`, or a screenshot part's steps.
    public struct Ran: Equatable, Sendable {
        /// "" (not run yet), "waiting" (a command part, until the checkout's
        /// checks finish), "running", "passed", "failed", "timedOut",
        /// "skipped" (over the limit), "error" (couldn't run: `note`).
        public var state = ""
        public var exitCode = -1
        public var durationMs = 0
        /// The limit it ran under.
        public var timeoutSeconds = 0
        /// Head and tail, with what was cut marked (capOutput).
        public var output = ""
        /// Why it didn't run, or ran only partly; a failed step's error.
        public var note = ""
        /// Screenshot parts: what was taken, in order.
        public var shots: [Shot] = []
        /// Screenshot parts: the step that failed, from 0.
        public var failedStep = -1
        /// Command parts: `output` lost some of the middle (capOutput).
        public var cut = false
        /// Command parts whose output was cut: the head and the tail kept,
        /// apart, without the "[… cut …]" mark. Expected texts are looked for
        /// in each, never across the two.
        public var kept: [String] = []
        /// The file with all it printed (or the page's errors): "" for none.
        public var outputFile = ""

        public init(state: String = "", exitCode: Int = -1, durationMs: Int = 0, timeoutSeconds: Int = 0,
                    output: String = "", note: String = "", shots: [Shot] = [], failedStep: Int = -1,
                    cut: Bool = false, kept: [String] = [], outputFile: String = "") {
            self.state = state
            self.exitCode = exitCode
            self.durationMs = durationMs
            self.timeoutSeconds = timeoutSeconds
            self.output = output
            self.note = note
            self.shots = shots
            self.failedStep = failedStep
            self.cut = cut
            self.kept = kept
            self.outputFile = outputFile
        }
    }

    /// A command part's expected result (`expect`).
    public struct Expect: Equatable, Sendable {
        public var set = false
        public var exit = 0
        public var contains: [String] = []
        public var lacks: [String] = []

        public init(set: Bool = false, exit: Int = 0, contains: [String] = [], lacks: [String] = []) {
            self.set = set
            self.exit = exit
            self.contains = contains
            self.lacks = lacks
        }
    }

    public struct Part: Equatable, Sendable {
        public var asked: String
        /// The agent's own words; empty: it claims none.
        public var proof: String
        /// test, command, note, screenshot
        public var kind: String
        /// kind "command": what Cortland runs; empty for the rest.
        public var run = ""
        /// kind "screenshot": what Cortland does in the browser.
        public var steps: [Step] = []
        public var ran = Ran()
        /// kind "command" with `run`: what it must show.
        public var expect = Expect()

        public init(asked: String, proof: String = "", kind: String = "note", run: String = "", steps: [Step] = [],
                    ran: Ran = Ran(), expect: Expect = Expect()) {
            self.asked = asked
            self.proof = proof
            self.kind = kind
            self.run = run
            self.steps = steps
            self.ran = ran
            self.expect = expect
        }

        /// A command part Cortland runs.
        public var runs: Bool { !run.isEmpty }
        /// A screenshot part whose steps Cortland runs.
        public var shoots: Bool { !steps.isEmpty }
    }

    /// What an agent sent (Linux's proof::Proof).
    public struct Submission: Equatable, Sendable {
        public var summary = ""
        public var parts: [Part] = []
        public var wantCard = false
        /// When Cortland got it.
        public var at: Date?
        /// The agent's checkout has a site ([proof] serve and url): its url,
        /// for Try it. Set by Cortland, never read from the agent.
        public var site = ""
        /// What the person asked for, from the task (requirementsIn). Set by
        /// Cortland, never read from the agent.
        public var asked: [String] = []
        /// "request", "part", "both", or "" (no checklist: coverage unknown).
        public var askedFrom = ""
        /// Cortland's copy of the JSON as the agent sent it (saveSent): a
        /// path. Set by Cortland, never read from the agent.
        public var sentFile = ""

        public init(summary: String = "", parts: [Part] = [], wantCard: Bool = false, at: Date? = nil,
                    site: String = "", asked: [String] = [], askedFrom: String = "") {
            self.summary = summary
            self.parts = parts
            self.wantCard = wantCard
            self.at = at
            self.site = site
            self.asked = asked
            self.askedFrom = askedFrom
        }

        public var atMs: Int64 { at.map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) } ?? 0 }
    }

    /// The judgment on a part (evidence()).
    public enum Evidence: String, Equatable, Sendable, CaseIterable {
        /// Cortland ran it, and an expected result it checked held.
        case verified
        /// Cortland ran it or took screenshots and nothing failed, but nothing was checked.
        case observed
        /// The agent's word only.
        case reported
        /// No proof at all.
        case unverified
        /// Cortland ran it and it failed, or what it expected didn't hold.
        case failed
        /// Cortland couldn't run it.
        case blocked
        /// Running, or waiting for the checks.
        case pending
    }

    /// One expected result of a part, for the card. `state` "held", "failed",
    /// "unknown", "notRun" or "pending". `counts` is false for one that only
    /// repeats what the agent put there itself.
    public struct Assertion: Equatable, Sendable {
        public var what: String
        public var state: String
        public var counts = true
        public var why = ""

        public init(what: String, state: String = "", counts: Bool = true, why: String = "") {
            self.what = what
            self.state = state
            self.counts = counts
            self.why = why
        }
    }

    public enum Level: String, Equatable, Sendable {
        case nothing, line, card
    }

    /// `[proof]` in .cortland/verify.toml.
    public struct Config: Equatable, Sendable {
        /// These files call for a card, whatever `never` says.
        public var always: [String] = []
        /// These don't, even when interfaceGlobs lists them.
        public var never: [String] = []
        /// command_timeout, seconds per command part.
        public var commandTimeout = Proof.defaultCommandTimeout
        /// max_commands, run per proof; the rest are skipped.
        public var maxCommands = Proof.defaultMaxCommands
        /// serve: the command that starts the site.
        public var serve = ""
        /// url: where it answers (http or https).
        public var url = ""
        /// serve_timeout: seconds to wait for `url` to answer.
        public var serveTimeout = Proof.defaultServeTimeout

        public init(always: [String] = [], never: [String] = [], commandTimeout: Int = Proof.defaultCommandTimeout,
                    maxCommands: Int = Proof.defaultMaxCommands, serve: String = "", url: String = "",
                    serveTimeout: Int = Proof.defaultServeTimeout) {
            self.always = always
            self.never = never
            self.commandTimeout = commandTimeout
            self.maxCommands = maxCommands
            self.serve = serve
            self.url = url
            self.serveTimeout = serveTimeout
        }
    }

    /// What Cortland knows when a task or turn finishes.
    public struct Signals: Equatable, Sendable {
        public var changed: [String] = []
        public var config = Config()
        public var requestAsks = false
        public var risky = false
        public var hasProof = false
        public var agentWantsCard = false

        public init(changed: [String] = [], config: Config = Config(), requestAsks: Bool = false, risky: Bool = false,
                    hasProof: Bool = false, agentWantsCard: Bool = false) {
            self.changed = changed
            self.config = config
            self.requestAsks = requestAsks
            self.risky = risky
            self.hasProof = hasProof
            self.agentWantsCard = agentWantsCard
        }
    }

    public struct Decision: Equatable, Sendable {
        public var level: Level = .nothing
        /// What made it a card, for the row's tooltip and tests.
        public var why: [String] = []
    }

    // MARK: - Limits

    public static let maxParts = 50
    public static let maxSummary = 500
    public static let maxField = 2000
    /// Output kept from a command part: its first and last half of this many
    /// bytes, with what's between cut and marked.
    public static let maxCommandOutput = 16 * 1024
    public static let defaultCommandTimeout = 60
    public static let defaultMaxCommands = 5
    public static let maxSteps = 30
    public static let maxShotParts = 5
    public static let maxStepText = 500
    public static let defaultServeTimeout = 60
    public static let stepTimeoutMs = 10_000
    public static let maxWaitMs = 10_000
    public static let maxExpectTexts = 10

    static let kinds = ["test", "command", "note", "screenshot"]
    static let actions = ["open", "click", "type", "wait", "shot", "reload", "expect", "gone"]
    /// Keys that go with a step rather than name one, and the step they go with.
    static let extras: [(String, String)] = [("into", "type"), ("text", "expect"), ("value", "expect")]

    public struct ParseError: Error, Equatable, CustomStringConvertible {
        public let description: String
        public init(_ d: String) { description = d }
    }
}

// MARK: - Text helpers

extension String {
    /// Trimmed, and every run of whitespace inside one space (Qt's simplified()).
    var simplifiedText: String {
        split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    var trimmedText: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

extension Proof {
    static func simplified(_ s: String) -> String { s.simplifiedText }

    static func quoted(_ s: String) -> String { "\"" + s + "\"" }
}

// MARK: - Parsing

extension Proof {
    private static func stringField(_ o: JSONObject, _ key: String, _ where_: String, limit: Int,
                                    fallback: String = "") throws -> String {
        guard let v = o[key], v != .null else { return fallback }
        guard case .string(let s) = v else { throw ParseError("\(where_)\"\(key)\" must be a string") }
        let out = s.trimmedText
        if out.count > limit { throw ParseError("\(where_)\"\(key)\" is too long: keep it under \(limit) characters") }
        return out
    }

    /// Parses what `cortland-ctl proof` reads on stdin.
    public static func parse(_ json: Data) throws -> Submission {
        let value: JSONValue
        do {
            value = try JSONDecoder().decode(JSONValue.self, from: json)
        } catch {
            throw ParseError("Not JSON: \(jsonErrorText(error))")
        }
        guard case .object(let o) = value else {
            throw ParseError("Send a JSON object: {\"summary\": …, \"parts\": [ … ]}")
        }
        return try fromJSON(o)
    }

    private static func jsonErrorText(_ error: Error) -> String {
        if case DecodingError.dataCorrupted(let ctx) = error {
            if let under = ctx.underlyingError as NSError?,
               let d = under.userInfo[NSDebugDescriptionErrorKey] as? String { return d }
            return ctx.debugDescription
        }
        return "\(error)"
    }

    public static func fromJSON(_ o: JSONObject) throws -> Submission {
        var p = Submission()
        p.summary = try stringField(o, "summary", "", limit: maxSummary)
        if p.summary.isEmpty { throw ParseError("\"summary\" is missing: one sentence, what was done") }
        guard case .array(let list)? = o["parts"] else {
            throw ParseError("\"parts\" must be a list of {\"asked\", \"proof\", \"kind\"}, one for every part of the request")
        }
        if list.isEmpty {
            throw ParseError("\"parts\" is empty: list every part of the request, with \"proof\": \"\" for one you couldn't prove")
        }
        if list.count > maxParts { throw ParseError("Too many parts: at most \(maxParts)") }
        for (i, item) in list.enumerated() {
            let w = "parts[\(i)]: "
            guard case .object(let po) = item else { throw ParseError(w + "must be an object") }
            var part = Part(asked: "")
            part.asked = try stringField(po, "asked", w, limit: maxField)
            if part.asked.isEmpty {
                throw ParseError(w + "\"asked\" is missing: the part of the request, in the person's words")
            }
            part.proof = try stringField(po, "proof", w, limit: maxField)
            part.kind = try stringField(po, "kind", w, limit: 40, fallback: "note")
            if part.kind.isEmpty { part.kind = "note" }
            if !kinds.contains(part.kind) {
                throw ParseError(w + "\"kind\" must be one of \(kinds.joined(separator: ", ")), not \"\(part.kind)\"")
            }
            // What Cortland runs; a `result` from the agent is never read.
            part.run = try stringField(po, "run", w, limit: maxField)
            if !part.run.isEmpty && part.kind != "command" {
                throw ParseError(w + "\"run\" goes only with \"kind\": \"command\"")
            }
            if let expect = po["expect"], expect != .null {
                if part.run.isEmpty {
                    throw ParseError(w + "\"expect\" goes only with \"run\": it's what Cortland checks in the command's output")
                }
                do { part.expect = try parseExpect(expect) } catch let e as ParseError { throw ParseError(w + e.description) }
            }
            if let steps = po["steps"], steps != .null {
                if part.kind != "screenshot" {
                    throw ParseError(w + "\"steps\" go only with \"kind\": \"screenshot\"")
                }
                do { part.steps = try parseSteps(steps) } catch let e as ParseError { throw ParseError(w + e.description) }
            }
            p.parts.append(part)
        }
        if let want = o["want"], want != .null {
            guard want.stringValue == "card" else { throw ParseError("\"want\" can only be \"card\" (or left out)") }
            p.wantCard = true
        }
        p.at = Date()
        return p
    }

    // MARK: Expect

    /// A command part's `expect`: {"exit": 0..255, "contains": "…" or ["…"],
    /// "lacks": "…" or ["…"]}, at least one of them.
    public static func parseExpect(_ value: JSONValue) throws -> Expect {
        guard case .object(let o) = value else {
            throw ParseError("\"expect\" must be an object such as {\"exit\": 0, \"contains\": [\"Saved\"]}")
        }
        var e = Expect(set: true)
        for key in o.keys.sorted() where !["exit", "contains", "lacks"].contains(key) {
            throw ParseError("\"expect\": \"\(key)\" isn't known; use exit, contains or lacks")
        }
        if o.isEmpty { throw ParseError("\"expect\" is empty: give exit, contains or lacks") }
        if let exit = o["exit"], exit != .null {
            guard case .number(let n) = exit, n >= 0, n <= 255, n == n.rounded() else {
                throw ParseError("\"expect\": \"exit\" is a number from 0 to 255")
            }
            e.exit = Int(n)
        }
        func texts(_ key: String) throws -> [String] {
            guard let v = o[key], v != .null else { return [] }
            let list: [JSONValue]
            switch v {
            case .string: list = [v]
            case .array(let a): list = a
            default: throw ParseError("\"expect\": \"\(key)\" is text or a list of texts")
            }
            if list.count > maxExpectTexts {
                throw ParseError("\"expect\": at most \(maxExpectTexts) texts in \"\(key)\"")
            }
            var out: [String] = []
            for t in list {
                guard case .string(let s) = t, !s.isEmpty else {
                    throw ParseError("\"expect\": \"\(key)\" has an empty or non-text entry")
                }
                // Spaces alone are in almost any output: they prove nothing.
                if key == "contains" && s.trimmedText.isEmpty {
                    throw ParseError("\"expect\": \"contains\" has a blank entry; expect text the command prints")
                }
                if s.count > maxStepText {
                    throw ParseError("\"expect\": an entry in \"\(key)\" is too long: keep it under \(maxStepText) characters")
                }
                out.append(s)
            }
            return out
        }
        e.contains = try texts("contains")
        e.lacks = try texts("lacks")
        return e
    }

    public static func expectToJSON(_ e: Expect) -> JSONObject {
        var o: JSONObject = ["exit": .number(Double(e.exit))]
        if !e.contains.isEmpty { o["contains"] = .array(e.contains.map { .string($0) }) }
        if !e.lacks.isEmpty { o["lacks"] = .array(e.lacks.map { .string($0) }) }
        return o
    }

    // MARK: Steps

    /// A "text=…" selector with no text once whitespace and quotes are gone.
    static func blankTextSelector(_ selector: String) -> Bool {
        guard selector.hasPrefix("text=") else { return false }
        var t = String(selector.dropFirst(5)).simplifiedText
        if t.count > 1, (t.hasPrefix("\"") && t.hasSuffix("\"")) || (t.hasPrefix("'") && t.hasSuffix("'")) {
            t = String(t.dropFirst().dropLast()).simplifiedText
        }
        return t.isEmpty
    }

    /// The element a CSS selector names by tag, when every alternative names one
    /// that isn't a form field ("li", "div > p", "h1.title"): such a selector has
    /// no value to check. Nil when any alternative could be a field (an input,
    /// textarea or select, or no tag, as in "#name" or ".x", which only the page
    /// can tell). "text=" finds by shown text, so the page tells that too.
    static func nonFieldTag(_ selector: String) -> String? {
        if selector.hasPrefix("text=") { return nil }
        // Brackets and parentheses hold attribute values and pseudo-class
        // arguments, which may hold anything, commas and spaces included.
        var flat = ""
        var depth = 0
        for c in selector {
            if c == "[" || c == "(" {
                if depth == 0 { flat.append(c) }
                depth += 1
            } else if c == "]" || c == ")" {
                if depth > 0 {
                    depth -= 1
                    if depth == 0 { flat.append(c) }
                }
            } else if depth == 0 {
                flat.append(c)
            }
        }
        var named: String?
        for alt in flat.split(separator: ",", omittingEmptySubsequences: false) {
            let compound = String(alt).trimmedText
                .split(omittingEmptySubsequences: false, whereSeparator: { $0.isWhitespace || ">+~".contains($0) }).last ?? ""
            guard let r = compound.range(of: "^([A-Za-z0-9_-]*\\|)?[A-Za-z][A-Za-z0-9_-]*", options: .regularExpression),
                  let tag = compound[r].split(separator: "|").last?.lowercased(),
                  !["input", "textarea", "select"].contains(tag) else { return nil }
            if named == nil { named = tag }
        }
        return named
    }

    /// Whether `path` names a page of the site: no scheme, no host.
    static func isSitePath(_ path: String) -> Bool {
        if path.hasPrefix("//") || path.contains("\\") { return false }
        if path.isEmpty { return true }
        // A scheme: letters, digits, + - . then ':' before any '/', '?' or '#'.
        if let colon = path.firstIndex(of: ":") {
            let before = path[..<colon]
            if !before.isEmpty, !before.contains(where: { "/?#".contains($0) }),
               before.first!.isLetter,
               before.allSatisfy({ $0.isLetter || $0.isNumber || "+-.".contains($0) }) {
                return false
            }
        }
        return URL(string: path, relativeTo: URL(string: "http://site/")) != nil
    }

    /// A screenshot part's `steps` (see the file's header).
    public static func parseSteps(_ value: JSONValue) throws -> [Step] {
        guard case .array(let list) = value else {
            throw ParseError("\"steps\" must be a list such as [{\"open\": \"/\"}, {\"shot\": \"Home\"}]")
        }
        if list.isEmpty { throw ParseError("\"steps\" is empty") }
        if list.count > maxSteps { throw ParseError("Too many steps: at most \(maxSteps)") }
        var steps: [Step] = []
        let extraKeys = Set(extras.map(\.0))
        for (i, item) in list.enumerated() {
            let w = "steps[\(i)]: "
            guard case .object(let o) = item else {
                throw ParseError(w + "must be an object, such as {\"click\": \"text=Save\"}")
            }
            var step = Step(action: "")
            for key in o.keys.sorted() {
                if extraKeys.contains(key) { continue }
                if !actions.contains(key) {
                    throw ParseError(w + "\"\(key)\" isn't a step; use one of \(actions.joined(separator: ", "))")
                }
                if !step.action.isEmpty {
                    throw ParseError(w + "one step per object (\"\(step.action)\" and \"\(key)\")")
                }
                step.action = key
            }
            if step.action.isEmpty {
                throw ParseError(w + "names no step; use one of \(actions.joined(separator: ", "))")
            }
            for (key, goesWith) in extras where o[key] != nil && step.action != goesWith {
                throw ParseError(w + "\"\(key)\" goes only with \"\(goesWith)\"")
            }
            let v = o[step.action] ?? .null
            if step.action == "reload" {
                let ok: Bool
                switch v {
                case .bool(true): ok = true
                case .string(let s): ok = s.isEmpty
                default: ok = false
                }
                if !ok { throw ParseError(w + "\"reload\" takes true: {\"reload\": true}") }
            } else if step.action == "wait", case .number(let ms) = v {
                if ms < 0 || ms > Double(maxWaitMs) {
                    throw ParseError(w + "\"wait\" in milliseconds is 0 to \(maxWaitMs)")
                }
                step.ms = Int(ms)
            } else {
                guard case .string(let s) = v else { throw ParseError(w + "\"\(step.action)\" must be a string") }
                step.value = s.trimmedText
                if step.value.count > maxStepText {
                    throw ParseError(w + "\"\(step.action)\" is too long: keep it under \(maxStepText) characters")
                }
                if step.value.isEmpty && step.action != "shot" && step.action != "open" {
                    throw ParseError(w + "\"\(step.action)\" is empty")
                }
                let selects = step.action != "shot" && step.action != "open" && step.action != "type"
                if selects && blankTextSelector(step.value) {
                    throw ParseError(w + "\"\(step.action)\": \"text=\" has no text to find")
                }
            }
            if step.action == "open" && !isSitePath(step.value) {
                throw ParseError(w + "\"open\" takes a path on the site, such as \"/settings\", not \"\(step.value)\"")
            }
            if step.action == "expect" {
                if o["text"] != nil && o["value"] != nil {
                    throw ParseError(w + "\"expect\" takes \"text\" or \"value\", not both")
                }
                for key in ["text", "value"] {
                    guard let want = o[key], want != .null else { continue }
                    guard case .string(let s) = want else { throw ParseError(w + "\"\(key)\" must be a string") }
                    if s.count > maxStepText { throw ParseError(w + "\"\(key)\" is too long") }
                    if key == "text" { step.text = s } else { step.field = s }
                }
                // Blank once its spaces are gone: it would be in any text. A
                // "value" may be empty: an empty field.
                if let t = step.text, t.simplifiedText.isEmpty {
                    throw ParseError(w + "\"text\" is blank; leave it out to expect only that it's visible")
                }
                // Only a field has a value: "value" on anything else would never hold.
                if step.field != nil, let tag = nonFieldTag(step.value) {
                    throw ParseError(w + "\"value\" is for a form field (input, textarea or select), "
                        + "and \(step.value) is a <\(tag)>; use \"text\" for what it shows")
                }
            }
            if step.action == "type", let into = o["into"], into != .null {
                guard case .string(let s) = into else { throw ParseError(w + "\"into\" must be a selector") }
                step.into = s.trimmedText
                if step.into.count > maxStepText { throw ParseError(w + "\"into\" is too long") }
                if blankTextSelector(step.into) { throw ParseError(w + "\"into\": \"text=\" has no text to find") }
            }
            steps.append(step)
        }
        return steps
    }

    /// The same list back, as the agent wrote it.
    public static func stepsToJSON(_ steps: [Step]) -> [JSONValue] {
        steps.map { s in
            var o: JSONObject = [:]
            if s.action == "wait" && s.ms >= 0 { o[s.action] = .number(Double(s.ms)) }
            else if s.action == "reload" { o[s.action] = .bool(true) }
            else { o[s.action] = .string(s.value) }
            if !s.into.isEmpty { o["into"] = .string(s.into) }
            if let t = s.text { o["text"] = .string(t) }
            if let f = s.field { o["value"] = .string(f) }
            return .object(o)
        }
    }

    /// One step for a line: "open /settings", "type \"Ada\" into #name", …
    public static func stepText(_ s: Step) -> String {
        if s.action == "wait" && s.ms >= 0 { return "wait \(s.ms) ms" }
        if s.action == "type" { return s.into.isEmpty ? "type \"\(s.value)\"" : "type \"\(s.value)\" into \(s.into)" }
        if s.action == "shot" { return s.value.isEmpty ? "shot" : "shot \"\(s.value)\"" }
        if s.action == "open" && s.value.isEmpty { return "open /" }
        if s.action == "reload" { return "reload" }
        if s.action == "expect", let f = s.field { return "expect \(s.value) value \"\(f)\"" }
        if s.action == "expect", let t = s.text { return "expect \(s.value) text \"\(t)\"" }
        return s.action + " " + s.value
    }

    /// A step that checks the page rather than drives it: "expect" and "gone".
    public static func checks(_ step: Step) -> Bool { step.action == "expect" || step.action == "gone" }

    // MARK: Ran

    public static func ranToJSON(_ r: Ran) -> JSONObject {
        var o: JSONObject = ["state": .string(r.state)]
        if r.exitCode >= 0 { o["exitCode"] = .number(Double(r.exitCode)) }
        if r.durationMs > 0 { o["durationMs"] = .number(Double(r.durationMs)) }
        if r.timeoutSeconds > 0 { o["timeoutSeconds"] = .number(Double(r.timeoutSeconds)) }
        if !r.output.isEmpty { o["output"] = .string(r.output) }
        if !r.note.isEmpty { o["note"] = .string(r.note) }
        if !r.shots.isEmpty {
            o["shots"] = .array(r.shots.map { shot in
                var so: JSONObject = ["label": .string(shot.label), "path": .string(shot.path)]
                if shot.failure { so["failure"] = .bool(true) }
                return .object(so)
            })
        }
        if r.failedStep >= 0 { o["failedStep"] = .number(Double(r.failedStep)) }
        if r.cut { o["cut"] = .bool(true) }
        if r.cut && !r.kept.isEmpty { o["kept"] = .array(r.kept.map { .string($0) }) }
        if !r.outputFile.isEmpty { o["outputFile"] = .string(r.outputFile) }
        return o
    }

    public static func ranFromJSON(_ o: JSONObject) -> Ran {
        var r = Ran()
        r.state = o["state"]?.stringValue ?? ""
        r.exitCode = o["exitCode"]?.intValue ?? -1
        r.durationMs = o["durationMs"]?.intValue ?? 0
        r.timeoutSeconds = o["timeoutSeconds"]?.intValue ?? 0
        r.output = o["output"]?.stringValue ?? ""
        r.note = o["note"]?.stringValue ?? ""
        for sv in o["shots"]?.arrayValue ?? [] {
            let so = sv.objectValue ?? [:]
            r.shots.append(Shot(label: so["label"]?.stringValue ?? "", path: so["path"]?.stringValue ?? "",
                                failure: so["failure"]?.boolValue ?? false))
        }
        r.failedStep = o["failedStep"]?.intValue ?? -1
        r.cut = o["cut"]?.boolValue ?? false
        if r.cut { r.kept = (o["kept"]?.arrayValue ?? []).compactMap(\.stringValue) }
        r.outputFile = o["outputFile"]?.stringValue ?? ""
        return r
    }

    // MARK: Whole proofs

    /// The same shape back (plus "atMs"), for the protocol and the task file.
    public static func toJSON(_ p: Submission) -> JSONObject {
        let parts: [JSONValue] = p.parts.map { part in
            var po: JSONObject = ["asked": .string(part.asked), "proof": .string(part.proof), "kind": .string(part.kind)]
            if part.runs || part.shoots {
                if part.runs {
                    po["run"] = .string(part.run)
                    if part.expect.set { po["expect"] = .object(expectToJSON(part.expect)) }
                } else {
                    po["steps"] = .array(stepsToJSON(part.steps))
                }
                po["result"] = .object(ranToJSON(part.ran))
            }
            return .object(po)
        }
        var o: JSONObject = ["summary": .string(p.summary), "parts": .array(parts)]
        if p.wantCard { o["want"] = .string("card") }
        if p.at != nil { o["atMs"] = .number(Double(p.atMs)) }
        if !p.site.isEmpty { o["site"] = .string(p.site) }
        if !p.asked.isEmpty { o["asked"] = .array(p.asked.map { .string($0) }) }
        if !p.askedFrom.isEmpty { o["askedFrom"] = .string(p.askedFrom) }
        if !p.sentFile.isEmpty { o["sentFile"] = .string(p.sentFile) }
        return o
    }

    /// toJSON's output read back, without validating; empty when `o` is.
    public static func stored(_ o: JSONObject?) -> Submission {
        var p = Submission()
        guard let o, !o.isEmpty else { return p }
        p.summary = o["summary"]?.stringValue ?? ""
        for v in o["parts"]?.arrayValue ?? [] {
            let po = v.objectValue ?? [:]
            var part = Part(asked: po["asked"]?.stringValue ?? "", proof: po["proof"]?.stringValue ?? "",
                            kind: po["kind"]?.stringValue ?? "", run: po["run"]?.stringValue ?? "")
            if part.runs, let e = po["expect"] { part.expect = (try? parseExpect(e)) ?? Expect() }
            if part.kind == "screenshot", let s = po["steps"] { part.steps = (try? parseSteps(s)) ?? [] }
            if part.runs || part.shoots { part.ran = ranFromJSON(po["result"]?.objectValue ?? [:]) }
            p.parts.append(part)
        }
        p.wantCard = o["want"]?.stringValue == "card"
        if let ms = o["atMs"]?.int64Value, ms > 0 { p.at = Date(timeIntervalSince1970: Double(ms) / 1000) }
        p.site = o["site"]?.stringValue ?? ""
        p.asked = (o["asked"]?.arrayValue ?? []).compactMap(\.stringValue)
        p.askedFrom = o["askedFrom"]?.stringValue ?? ""
        p.sentFile = o["sentFile"]?.stringValue ?? ""
        return p
    }

    /// The atMs a stored proof was sent at (0 for none).
    public static func storedAt(_ o: JSONObject?) -> Int64 { o?["atMs"]?.int64Value ?? 0 }
}

// MARK: - Levels and the files that call for a card

extension Proof {
    /// The interface files whose change calls for a card, unless `[proof]`
    /// says otherwise: pages, styles, components, and templates. `.astro`,
    /// `.mdx`, `.sass` and `.less` count; plain `.md` doesn't.
    public static let interfaceGlobs: [String] = [
        "*.html", "*.htm", "*.css", "*.scss", "*.sass", "*.less", "*.tsx", "*.jsx", "*.vue", "*.svelte",
        "*.astro", "*.mdx", "*.qml",
        // templates
        "**/templates/**", "*.erb", "*.hbs", "*.handlebars", "*.mustache", "*.ejs", "*.njk", "*.jinja",
        "*.jinja2", "*.j2", "*.twig", "*.liquid", "*.pug", "*.haml", "*.slim", "*.tmpl", "*.tpl", "*.gohtml",
    ]

    nonisolated(unsafe) private static var globCache: [String: NSRegularExpression] = [:]
    private static let globCacheLock = NSLock()

    private static func globRegex(_ glob: String) -> NSRegularExpression? {
        globCacheLock.lock()
        defer { globCacheLock.unlock() }
        if let r = globCache[glob] { return r }
        var re = ""
        let chars = Array(glob)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c == "*" {
                if i + 1 < chars.count && chars[i + 1] == "*" {
                    i += 1
                    // "**/" is any folders, none included.
                    if i + 1 < chars.count && chars[i + 1] == "/" {
                        i += 1
                        re += "(?:.*/)?"
                    } else {
                        re += ".*"
                    }
                } else {
                    re += "[^/]*"
                }
            } else if c == "?" {
                re += "[^/]"
            } else {
                re += NSRegularExpression.escapedPattern(for: String(c))
            }
            i += 1
        }
        let regex = try? NSRegularExpression(pattern: "^" + re + "$", options: [.dotMatchesLineSeparators])
        if globCache.count > 512 { globCache = [:] }
        globCache[glob] = regex
        return regex
    }

    /// Whether a repository-relative path matches a glob. `*` and `?` stay
    /// within a path segment, `**` crosses them; a glob without `/` matches the
    /// file's name in any folder ("*.qml"), one with `/` the whole path.
    public static func matches(_ globIn: String, _ pathIn: String) -> Bool {
        var glob = globIn.trimmedText
        var path = pathIn.replacingOccurrences(of: "\\", with: "/")
        while path.hasPrefix("./") { path.removeFirst(2) }
        while glob.hasPrefix("./") { glob.removeFirst(2) }
        if glob.hasPrefix("/") { glob.removeFirst() }
        guard !glob.isEmpty, !path.isEmpty, let re = globRegex(glob) else { return false }
        func hit(_ s: String) -> Bool { re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil }
        if hit(path) { return true }
        if !glob.contains("/") { return hit(String(path.split(separator: "/").last ?? "")) }
        return false
    }

    public static func matchesAny(_ globs: [String], _ path: String) -> Bool {
        globs.contains { matches($0, path) }
    }

    /// From the `[proof]` table (TOML values as Swift values: String, Int,
    /// [Any]). Entries that aren't strings are skipped; numbers out of range
    /// keep the default; a `url` that isn't http(s) with a host is dropped.
    public static func configFrom(_ table: [String: Any]) -> Config {
        func strings(_ v: Any?) -> [String] {
            if let s = v as? String {
                let t = s.trimmedText
                return t.isEmpty ? [] : [t]
            }
            guard let list = v as? [Any] else { return [] }
            return list.compactMap { ($0 as? String)?.trimmedText }.filter { !$0.isEmpty }
        }
        var c = Config(always: strings(table["always"]), never: strings(table["never"]))
        func number(_ key: String, _ lo: Int, _ hi: Int) -> Int? {
            guard let v = table[key], !(v is String), !(v is Bool) else { return nil }
            let n: Int?
            if let i = v as? Int { n = i } else if let i = v as? Int64 { n = Int(i) } else if let d = v as? Double, d == d.rounded() { n = Int(d) } else { n = nil }
            guard let n, n >= lo, n <= hi else { return nil }
            return n
        }
        if let n = number("command_timeout", 1, 3600) { c.commandTimeout = n }
        if let n = number("max_commands", 0, 20) { c.maxCommands = n }
        if let n = number("serve_timeout", 1, 600) { c.serveTimeout = n }
        c.serve = (table["serve"] as? String)?.trimmedText ?? ""
        let url = (table["url"] as? String)?.trimmedText ?? ""
        if let u = URL(string: url), let scheme = u.scheme?.lowercased(), scheme == "http" || scheme == "https",
           let host = u.host, !host.isEmpty {
            c.url = u.absoluteString
        }
        return c
    }

    /// The changed files that call for a card under `config`.
    public static func cardFiles(_ changed: [String], _ config: Config) -> [String] {
        changed.filter { matchesAny(config.always, $0) || (matchesAny(interfaceGlobs, $0) && !matchesAny(config.never, $0)) }
    }

    /// Every changed file is one `never` covers (and `always` doesn't): the
    /// repository turned off cards for this change.
    public static func cardsOff(_ changed: [String], _ config: Config) -> Bool {
        if config.never.isEmpty || changed.isEmpty { return false }
        for f in changed where matchesAny(config.always, f) || !matchesAny(config.never, f) { return false }
        return true
    }

    private static let asksRegex = try! NSRegularExpression(
        pattern: #"\b(show me (that )?(it|this|they|that) (works?|passes|pass)|prove (it|that|to me|this)|proof that|with proof|show (me )?(the )?proof|demonstrate (it|that))\b"#,
        options: [.caseInsensitive])

    /// Whether the request (or a worker's part) asks for proof: "show me it
    /// works", "prove it", "with proof", … (not a bare "show me").
    public static func asksForProof(_ text: String) -> Bool {
        asksRegex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    /// A pane's agent began a new turn (hook-reported "working" from "done",
    /// "idle" or no state yet): a plain pane's proof from the turn before is stale.
    public static func startsTurn(previous: String, next: String, hookAuthoritative: Bool) -> Bool {
        hookAuthoritative && next == "working" && (previous.isEmpty || previous == "done" || previous == "idle")
    }

    public static func decide(_ s: Signals) -> Decision {
        var d = Decision()
        if s.changed.isEmpty {
            // Nothing changed, nothing to show; but the agent may raise it.
            if !s.hasProof { return d }
            d.level = .line
        } else {
            d.level = .line
            let ui = cardFiles(s.changed, s.config)
            if !ui.isEmpty {
                let more = ui.count - 3
                d.why.append("interface files changed: " + ui.prefix(3).joined(separator: ", ")
                             + (more > 0 ? " and \(more) more" : ""))
            }
            if s.risky && !cardsOff(s.changed, s.config) { d.why.append("the risky change alarm flagged it") }
        }
        if s.requestAsks { d.why.append("the request asked for proof") }
        if s.hasProof && s.agentWantsCard { d.why.append("the agent asked for a card") }
        if !d.why.isEmpty { d.level = .card }
        return d
    }

    /// The inbox line: the proof's summary, else the report's first line, then
    /// the checks ("Fixed RSS dates · checks passed").
    public static func line(_ p: Submission, report: String, checks: String) -> String {
        var what = p.summary.simplifiedText
        if what.isEmpty {
            what = String(report.trimmedText.split(separator: "\n", omittingEmptySubsequences: false).first ?? "").simplifiedText
        }
        if what.count > 160 { what = String(what.prefix(159)) + "…" }
        if what.isEmpty { what = "Finished" }
        return checks.isEmpty ? what : what + " · " + checks
    }

    /// "Proof ready", or with none sent "Proof ready: no proof sent".
    public static func cardTitle(proofSent: Bool) -> String {
        proofSent ? "Proof ready" : "Proof ready: no proof sent"
    }
}

// MARK: - Judging

extension Proof {
    public static func evidenceText(_ e: Evidence) -> String {
        switch e {
        case .verified: return "verified"
        case .observed: return "seen, not checked"
        case .reported: return "the agent's word"
        case .unverified: return "not proved"
        case .failed: return "failed"
        case .blocked: return "couldn't run"
        case .pending: return "still running"
        }
    }

    /// ✓ verified, ~ observed or reported, … pending, ✗ the rest.
    public static func markOf(_ e: Evidence) -> String {
        switch e {
        case .verified: return "✓"
        case .observed, .reported: return "~"
        case .pending: return "…"
        case .unverified, .failed, .blocked: return "✗"
        }
    }

    static func isPendingState(_ state: String) -> Bool { state.isEmpty || state == "running" || state == "waiting" }
    static func isBlockedState(_ state: String) -> Bool { state == "error" || state == "skipped" }

    /// What a screenshot step expects, for a line.
    static func expectText(_ s: Step) -> String {
        if s.action == "gone" { return "\(s.value) is gone" }
        if let f = s.field { return "\(s.value) has the value \(quoted(f))" }
        if let t = s.text { return "\(s.value) shows \(quoted(t))" }
        return "\(s.value) is visible"
    }

    /// Where an "open" goes: (path+query, fragment?) for telling whether it
    /// loads a fresh document.
    private static func openTarget(_ path: String) -> (page: String, hasFragment: Bool) {
        let base = URL(string: "http://site/")!
        let u = URL(string: path.isEmpty ? "/" : path, relativeTo: base)?.absoluteURL
        guard let u else { return (path, false) }
        var c = URLComponents(url: u, resolvingAgainstBaseURL: true)
        let hasFragment = c?.fragment != nil
        c?.fragment = nil
        return (c?.string ?? u.absoluteString, hasFragment)
    }

    /// Why a step's check only repeats what the steps typed: something was
    /// typed earlier and no fresh document has loaded since.
    static func echoOfTyping(_ steps: [Step], _ at: Int) -> String {
        let s = steps[at]
        guard s.action == "expect", s.field != nil || s.text != nil else { return "" }
        let want = (s.field ?? s.text ?? "").simplifiedText.lowercased()
        var page = openTarget("/").page
        var fresh = -1
        for i in 0..<at {
            let step = steps[i]
            if step.action == "reload" {
                fresh = i
            } else if step.action == "open" {
                let to = openTarget(step.value)
                let sameDocument = to.hasFragment && i > 0 && to.page == page
                if !sameDocument { fresh = i }
                page = to.page
            }
        }
        var i = at - 1
        while i > fresh {
            let before = steps[i]
            defer { i -= 1 }
            guard before.action == "type", !before.value.isEmpty else { continue }
            let typed = before.value.simplifiedText.lowercased()
            let sameField = before.into.isEmpty || before.into == s.value
            let partOfIt = !want.isEmpty && typed.contains(want)
            let holdsIt = typed.count >= 3 && want.contains(typed)
            if sameField || partOfIt || holdsIt {
                return "it reads back what step \(i + 1) typed, with no reload or new page between: it shows the page, not that anything was kept"
            }
        }
        return ""
    }

    public static func assertions(_ part: Part) -> [Assertion] {
        var out: [Assertion] = []
        let r = part.ran
        if part.shoots {
            var at: [Int] = []
            for (i, step) in part.steps.enumerated() where checks(step) {
                var a = Assertion(what: expectText(step))
                if isPendingState(r.state) { a.state = "pending" }
                else if r.state == "passed" { a.state = "held" }
                else if r.state == "failed" && r.failedStep >= 0 {
                    a.state = i < r.failedStep ? "held" : i == r.failedStep ? "failed" : "notRun"
                    if i == r.failedStep { a.why = r.note }
                } else { a.state = "notRun" }
                let echo = echoOfTyping(part.steps, i)
                if !echo.isEmpty {
                    a.counts = false
                    if a.why.isEmpty { a.why = echo }
                }
                out.append(a)
                at.append(i)
            }
            // A "gone" passes on any wrong page: it counts only beside a
            // positive check that held and counts on the same page.
            var pageOf = [Int](repeating: 0, count: part.steps.count)
            var page = 0
            for (i, step) in part.steps.enumerated() {
                if step.action == "open" || step.action == "reload" { page += 1 }
                pageOf[i] = page
            }
            for k in out.indices where part.steps[at[k]].action == "gone" && out[k].counts {
                var anchored = false
                for j in out.indices
                where part.steps[at[j]].action == "expect" && pageOf[at[j]] == pageOf[at[k]] && out[j].counts
                    && out[j].state == "held" {
                    anchored = true
                }
                if !anchored {
                    out[k].counts = false
                    if out[k].why.isEmpty {
                        out[k].why = "nothing seen on that page proves it's the right one (an error page has no such thing either): add an expect for something that should be there"
                    }
                }
            }
            return out
        }
        guard part.runs, part.expect.set else { return out }
        let e = part.expect
        let ran = r.state == "passed" || r.state == "failed"
        let exited = ran && r.exitCode >= 0
        func state(_ held: Bool) -> String {
            if isPendingState(r.state) { return "pending" }
            if !exited { return r.state == "timedOut" || r.state == "failed" ? "failed" : "notRun" }
            return held ? "held" : "failed"
        }
        var exit = Assertion(what: "exit \(e.exit)", state: state(r.exitCode == e.exit))
        if exit.state == "failed" { exit.why = exited ? "it exited \(r.exitCode)" : ranText(part) }
        out.append(exit)
        // Only what the process printed: with nothing cut that's `output`;
        // cut, the head and tail kept, each on its own.
        func printed(_ text: String) -> Bool {
            if !r.cut { return r.output.contains(text) }
            return r.kept.contains { $0.contains(text) }
        }
        for text in e.contains {
            var a = Assertion(what: "output has \(quoted(text))")
            let found = printed(text)
            if !exited { a.state = state(false) == "pending" ? "pending" : "notRun" }
            else if found { a.state = "held" }
            else if r.cut {
                a.state = "unknown"
                a.why = "not in the output Cortland kept; the middle was cut, so it may be there"
            } else {
                a.state = "failed"
                a.why = "not in the output"
            }
            if text.trimmedText.isEmpty {
                a.counts = false
                if a.why.isEmpty { a.why = "blank text is in almost any output, so it proves nothing" }
            } else if part.run.contains(text) {
                a.counts = false
                if a.why.isEmpty { a.why = "the command itself has this text, so its output proves nothing" }
            }
            out.append(a)
        }
        for text in e.lacks {
            var a = Assertion(what: "output lacks \(quoted(text))")
            let found = printed(text)
            if !exited { a.state = state(false) == "pending" ? "pending" : "notRun" }
            else if found {
                a.state = "failed"
                a.why = "it's in the output"
            } else if r.cut {
                a.state = "unknown"
                a.why = "the middle of the output was cut, so it may be there"
            } else { a.state = "held" }
            // Missing text proves little alone: it counts only beside a
            // "contains" that held and counts.
            var anchored = false
            var j = 1
            while j <= e.contains.count && j < out.count {
                if out[j].counts && out[j].state == "held" { anchored = true }
                j += 1
            }
            if !anchored {
                a.counts = false
                if a.why.isEmpty {
                    a.why = "any output without it passes, the wrong one too: add a \"contains\" for what it should print"
                }
            }
            out.append(a)
        }
        return out
    }

    public static func evidence(_ part: Part) -> Evidence {
        if !part.runs && !part.shoots { return part.proof.trimmedText.isEmpty ? .unverified : .reported }
        let st = part.ran.state
        if isPendingState(st) { return .pending }
        if isBlockedState(st) { return .blocked }
        let list = assertions(part)
        let anyFailed = list.contains { $0.state == "failed" }
        let anyUnknown = list.contains { $0.state == "unknown" }
        if part.shoots {
            if st != "passed" || anyFailed { return .failed }
            return list.contains { $0.counts && $0.state == "held" } ? .verified : .observed
        }
        // A command.
        if st == "timedOut" { return .failed }
        if !part.expect.set { return st == "passed" ? .observed : .failed }
        if anyFailed { return .failed }
        if anyUnknown { return .observed }
        // The exit code alone shows only that something ran.
        var verifies = false
        var i = 1
        while i <= part.expect.contains.count && i < list.count {
            if list[i].counts && list[i].state == "held" { verifies = true }
            i += 1
        }
        return verifies ? .verified : .observed
    }

    /// Whether a part is proved: verified, and nothing less.
    public static func proved(_ part: Part) -> Bool { evidence(part) == .verified }
}

// MARK: - What the person asked for

extension Proof {
    /// Lower case, letters and digits, single spaces. "+" and "#" right after
    /// a letter, digit or another of them stay in the word. A word that starts
    /// with "-" or "--" is a flag: its dashes stay and its case is kept.
    static func plain(_ s: String) -> String {
        var out = ""
        var space = false
        var flag = false
        let chars = Array(s)
        var i = 0
        func isLN(_ c: Character) -> Bool { c.isLetter || c.isNumber }
        while i < chars.count {
            let c = chars[i]
            defer { i += 1 }
            // "don't" is one word: "dont".
            if c == "'" || c == "\u{2019}" { continue }
            let wordStart = out.isEmpty || space
            if c == "-" && wordStart {
                var j = i
                while j < chars.count && chars[j] == "-" { j += 1 }
                if j - i <= 2 && j < chars.count && isLN(chars[j]) {
                    if !out.isEmpty { out += " " }
                    out += String(chars[i..<j])
                    space = false
                    flag = true
                    i = j - 1
                    continue
                }
            }
            if isLN(c) {
                if space && !out.isEmpty { out += " " }
                if space || out.isEmpty { flag = false }
                space = false
                out += flag ? String(c) : c.lowercased()
            } else if (c == "+" || c == "#") && !space && !out.isEmpty {
                out.append(c)
            } else if flag && c == "-" && !space && i + 1 < chars.count && isLN(chars[i + 1]) {
                out.append(c)  // "--dry-run" is one flag
            } else {
                space = true
            }
        }
        return out
    }

    static let stopWords: Set<String> = [
        "the", "and", "for", "with", "that", "this", "from", "into", "its", "are", "was", "but", "all", "any", "can",
        "when", "then", "make", "should", "have", "has", "they", "them", "you", "your", "our", "each",
        "a", "an", "to", "of", "in", "on", "is", "be", "it", "as", "or", "at", "by", "if", "so", "we",
    ]

    static func words(_ plainText: String) -> [String] {
        var out: [String] = []
        for w in plainText.split(separator: " ").map(String.init) where !stopWords.contains(w) && !out.contains(w) {
            out.append(w)
        }
        return out
    }

    private static let itemRegex = try! NSRegularExpression(pattern: #"^( *)(?:[-*+]|\d{1,3}[.)])\s+(?:\[[ xX]\]\s+)?(\S.*)$"#)
    private static let fenceRegex = try! NSRegularExpression(pattern: #"^\s*(```|~~~)"#)

    /// The text's markdown lists (outside code fences), each the top-level
    /// items' text. `unclear` is set when a line that isn't indented follows
    /// an item straight away.
    static func listsIn(_ text: String) -> (lists: [[String]], unclear: Bool) {
        var lists: [[String]] = []
        var inList = false, inFence = false, afterItem = false, unclear = false
        var top = 0
        func add(_ more: String, _ joint: String) {
            let what = more.simplifiedText
            if !what.isEmpty, !lists.isEmpty, !lists[lists.count - 1].isEmpty {
                lists[lists.count - 1][lists[lists.count - 1].count - 1] += joint + what
            }
        }
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw).replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\t", with: "    ")
            let range = NSRange(line.startIndex..., in: line)
            if fenceRegex.firstMatch(in: line, range: range) != nil {
                inFence.toggle()
                inList = false
                afterItem = false
                continue
            }
            if inFence { continue }
            if line.trimmedText.isEmpty {
                afterItem = false
                continue
            }
            let m = itemRegex.firstMatch(in: line, range: range)
            let indent = line.prefix(while: { $0 == " " }).count
            let itemText = m.flatMap { Range($0.range(at: 2), in: line) }.map { String(line[$0]) }
            if inList && indent > top {
                if let itemText { add(itemText, "; ") } else { add(line, " ") }
                afterItem = true
                continue
            }
            if let itemText, indent <= 3 {
                if !inList {
                    lists.append([])
                    top = indent
                }
                inList = true
                afterItem = true
                lists[lists.count - 1].append(itemText.simplifiedText)
                continue
            }
            if inList && afterItem { unclear = true }
            inList = false
            afterItem = false
        }
        return (lists.map { $0.filter { !$0.isEmpty } }, unclear)
    }

    /// The top-level items of the one list in `text`; none for prose, several
    /// lists, or too many items.
    public static func requirementsIn(_ text: String) -> [String] {
        let (lists, unclear) = listsIn(text)
        guard !unclear, lists.count == 1, let first = lists.first, !first.isEmpty, first.count <= maxParts else { return [] }
        return first
    }

    /// The person's checklist for a worker's proof, and where it came from
    /// ("request", "part", "both" or "").
    public static func askedFor(request: String, part: String, soleWorker: Bool) -> (asked: [String], from: String) {
        var out = soleWorker ? requirementsIn(request) : []
        if soleWorker && out.isEmpty {
            let listed = listsIn(request).lists.contains { !$0.isEmpty }
            if listed { return ([], "") }
        }
        let own = requirementsIn(part)
        let fromRequest = !out.isEmpty
        var added = false
        let requested = out
        for item in own where !requested.contains(where: { plain($0) == plain(item) }) {
            out.append(item)
            added = true
        }
        let from = out.isEmpty ? "" : !fromRequest ? "part" : added ? "both" : "request"
        return (out, from)
    }

    static let negationWords: Set<String> = [
        "not", "no", "never", "without", "dont", "doesnt", "didnt", "cant", "cannot", "shouldnt", "mustnt", "wont",
        "isnt", "arent", "nor", "none",
    ]

    static func negations(_ plainText: String) -> [String] {
        Array(Set(plainText.split(separator: " ").map(String.init).filter { negationWords.contains($0) })).sorted()
    }

    /// 2 when `asked` is the requirement, 1 for a partial match, 0 for none.
    static func matchStrength(_ asked: String, _ requirement: String) -> Int {
        let a = plain(asked), r = plain(requirement)
        if a.isEmpty || r.isEmpty { return 0 }
        if a == r { return 2 }
        if negations(a) != negations(r) { return 0 }
        let need = words(r)
        if need.isEmpty { return 0 }
        let have = Set(words(a))
        return need.allSatisfy(have.contains) ? 1 : 0
    }

    public static func covers(_ asked: String, _ requirement: String) -> Bool { matchStrength(asked, requirement) > 0 }

    /// For each item of `asked`, the parts that cover it (conservative: an
    /// ambiguous match covers none).
    public static func coverage(_ asked: [String], _ parts: [Part]) -> [[Int]] {
        var out = [[Int]](repeating: [], count: asked.count)
        for (i, part) in parts.enumerated() {
            var exact: [Int] = [], partial: [Int] = []
            for (r, item) in asked.enumerated() {
                let m = matchStrength(part.asked, item)
                if m == 2 { exact.append(r) } else if m == 1 { partial.append(r) }
            }
            let by = exact.count == 1 ? exact : exact.isEmpty && partial.count == 1 ? partial : []
            for r in by { out[r].append(i) }
        }
        return out
    }
}

// MARK: - Command output

extension Proof {
    struct Capped {
        var whole = true
        var head = Data()
        var tail = Data()
        var cut = 0
    }

    private static func wholeLines(_ bytes: Data, head: Bool) -> Data {
        let b = [UInt8](bytes)
        if head {
            guard let nl = b.lastIndex(of: 0x0A), nl > 0 else { return bytes }
            return Data(b[..<nl])
        }
        guard let nl = b.firstIndex(of: 0x0A), nl + 1 < b.count else { return bytes }
        return Data(b[(nl + 1)...])
    }

    static func humanBytes(_ n: Int) -> String {
        if n < 1024 { return n == 1 ? "1 byte" : "\(n) bytes" }
        if n < 1024 * 1024 { return "\((n + 512) / 1024) KB" }
        return String(format: "%.1f MB", Double(n) / (1024 * 1024))
    }

    static func capped(_ head: Data, _ tail: Data, _ dropped: Int, _ cap: Int) -> Capped {
        let half = cap / 2
        var c = Capped()
        var h = head, t = tail
        c.cut = dropped
        if c.cut == 0 && h.count + t.count <= cap {
            c.head = h + t
            return c
        }
        c.whole = false
        if h.count > half {
            c.cut += h.count - half
            h = h.prefix(half)
        }
        if t.count > half {
            c.cut += t.count - half
            t = t.suffix(half)
        }
        c.head = wholeLines(Data(h), head: true)
        c.tail = wholeLines(Data(t), head: false)
        c.cut += (h.count - c.head.count) + (t.count - c.tail.count)
        return c
    }

    private static func text(_ d: Data) -> String { String(decoding: d, as: UTF8.self) }

    /// A command's output for the card: all of it within `cap` bytes, else its
    /// head and tail (cut at line ends) and a line saying how much was cut.
    /// `dropped` is what was discarded before.
    public static func capOutput(head: Data, tail: Data, dropped: Int, cap: Int = maxCommandOutput) -> String {
        let c = capped(head, tail, dropped, cap)
        if c.whole { return text(c.head) }
        var out = text(c.head)
        if !out.isEmpty && !out.hasSuffix("\n") { out += "\n" }
        out += "[… \(humanBytes(c.cut)) cut …]"
        if !c.tail.isEmpty { out += "\n" + text(c.tail) }
        return out
    }

    /// The process's own output that capOutput keeps: the head and the tail
    /// apart, or the whole output when nothing is cut.
    public static func keptOutput(head: Data, tail: Data, dropped: Int, cap: Int = maxCommandOutput) -> [String] {
        let c = capped(head, tail, dropped, cap)
        if c.whole { return [text(c.head)] }
        return [text(c.head), text(c.tail)]
    }

    /// Whether capOutput cut anything.
    public static func outputCut(head: Data, tail: Data, dropped: Int, cap: Int = maxCommandOutput) -> Bool {
        dropped > 0 || head.count + tail.count > cap
    }
}

// MARK: - Running commands and screenshots

extension Proof {
    /// What came of a command part, for a line.
    public static func ranText(_ part: Part) -> String {
        let r = part.ran
        if part.shoots {
            let taken = r.shots.filter { !$0.failure }.count
            if r.state == "passed" { return taken == 1 ? "1 screenshot" : "\(taken) screenshots" }
            if r.state == "failed" {
                return r.failedStep >= 0 && r.failedStep < part.steps.count
                    ? "step \(r.failedStep + 1) failed (\(stepText(part.steps[r.failedStep]))): \(r.note)"
                    : "failed: \(r.note)"
            }
            if r.state == "skipped" || r.state == "error" { return "no screenshots: \(r.note)" }
            if r.state == "running" { return "taking screenshots" }
            return "not run yet"
        }
        if r.state == "passed" { return "exit 0" }
        if r.state == "failed" { return r.exitCode >= 0 ? "exit \(r.exitCode)" : "failed: \(r.note.isEmpty ? "killed" : r.note)" }
        if r.state == "timedOut" { return "timed out after \(r.timeoutSeconds) s" }
        if r.state == "skipped" || r.state == "error" { return "not run: \(r.note)" }
        if r.state == "waiting" { return "waiting for the checks" }
        if r.state == "running" { return "running" }
        return "not run yet"
    }

    /// Before a proof's commands run: the first `config.maxCommands` command
    /// parts with `run` become "running", the rest "skipped". Returns the
    /// commands to run, in order.
    public static func prepareCommands(_ p: inout Submission, _ config: Config) -> [String] {
        var out: [String] = []
        for i in p.parts.indices where p.parts[i].runs {
            p.parts[i].ran = Ran(timeoutSeconds: config.commandTimeout)
            if out.count < config.maxCommands {
                p.parts[i].ran.state = "running"
                out.append(p.parts[i].run)
            } else {
                p.parts[i].ran.state = "skipped"
                p.parts[i].ran.note = config.maxCommands == 1
                    ? "Cortland runs at most 1 command per proof ([proof] max_commands)"
                    : "Cortland runs at most \(config.maxCommands) commands per proof ([proof] max_commands)"
            }
        }
        return out
    }

    public static func skippedCommands(_ p: Submission) -> Int {
        p.parts.filter { $0.runs && $0.ran.state == "skipped" }.count
    }

    /// Whether a part Cortland runs hasn't finished: "running" or "waiting".
    public static func pending(_ part: Part) -> Bool {
        (part.runs || part.shoots) && (part.ran.state == "running" || part.ran.state == "waiting")
    }

    /// The commands wait while the checkout's checks run, and start when they
    /// finish. False when no part changed.
    @discardableResult
    public static func setWaiting(_ p: inout Submission, _ waiting: Bool) -> Bool {
        let from = waiting ? "running" : "waiting"
        var changed = false
        for i in p.parts.indices where p.parts[i].runs && p.parts[i].ran.state == from {
            p.parts[i].ran.state = waiting ? "waiting" : "running"
            changed = true
        }
        return changed
    }

    public static let restartedText = "Cortland restarted before it finished"

    /// Cortland restarted while the proof's commands or screenshots were
    /// pending: they become "error". False when nothing was pending.
    @discardableResult
    public static func abandonRuns(_ p: inout Submission, why: String = "") -> Bool {
        var changed = false
        for i in p.parts.indices where pending(p.parts[i]) {
            p.parts[i].ran.state = "error"
            p.parts[i].ran.note = why.isEmpty ? restartedText : why
            changed = true
        }
        return changed
    }

    /// What ran, in prepareCommands' order, onto the parts still pending.
    public static func applyRan(_ p: inout Submission, _ results: [Ran]) {
        var next = 0
        for i in p.parts.indices where p.parts[i].runs && pending(p.parts[i]) {
            if next >= results.count { break }
            p.parts[i].ran = results[next]
            next += 1
        }
    }

    /// For the task log once they've run.
    public static func ranLog(_ p: Submission) -> String {
        let lines = p.parts.filter(\.runs).map { part in
            "\(markOf(evidence(part))) $ \(part.run.simplifiedText) → \(ranText(part)) (\(evidenceText(evidence(part))))"
        }
        return lines.isEmpty ? "" : "Ran the proof's commands:\n" + lines.joined(separator: "\n")
    }

    /// Before a proof's screenshots are taken (and for every proof: it sets
    /// `site`): the first maxShotParts screenshot parts with steps become
    /// "running", the rest "skipped"; with no `serve` or `url`, all "error".
    public static func prepareShots(_ p: inout Submission, _ config: Config) -> [[Step]] {
        var out: [[Step]] = []
        p.site = !config.serve.isEmpty && !config.url.isEmpty ? config.url : ""
        let missing = config.serve.isEmpty
            ? "no [proof] serve in .cortland/verify.toml, so Cortland can't start the site"
            : config.url.isEmpty
                ? "no [proof] url in .cortland/verify.toml, so Cortland doesn't know where the site answers"
                : ""
        for i in p.parts.indices where p.parts[i].shoots {
            p.parts[i].ran = Ran()
            if !missing.isEmpty {
                p.parts[i].ran.state = "error"
                p.parts[i].ran.note = missing
            } else if out.count < maxShotParts {
                p.parts[i].ran.state = "running"
                out.append(p.parts[i].steps)
            } else {
                p.parts[i].ran.state = "skipped"
                p.parts[i].ran.note = "Cortland takes screenshots for at most \(maxShotParts) parts per proof"
            }
        }
        return out
    }

    public static let siteNotAllowedText = "Approve this repository's checks to let Cortland start its site"

    /// The site can't start: the parts prepareShots made "running" become
    /// "error" with `why`, and `site` is cleared (no Try it).
    public static func refuseShots(_ p: inout Submission, _ why: String) {
        p.site = ""
        for i in p.parts.indices where p.parts[i].shoots && p.parts[i].ran.state == "running" {
            p.parts[i].ran.state = "error"
            p.parts[i].ran.note = why
        }
    }

    /// What was taken, in prepareShots' order, onto the parts still "running".
    public static func applyShots(_ p: inout Submission, _ results: [Ran]) {
        var next = 0
        for i in p.parts.indices where p.parts[i].shoots && p.parts[i].ran.state == "running" {
            if next >= results.count { break }
            p.parts[i].ran = results[next]
            next += 1
            if p.parts[i].ran.state == "error" && p.parts[i].ran.note == siteNotAllowedText { p.site = "" }
        }
    }

    public static func shotLog(_ p: Submission) -> String {
        let lines = p.parts.filter(\.shoots).map { part in
            "\(markOf(evidence(part))) \(part.asked.simplifiedText) → \(ranText(part)) (\(evidenceText(evidence(part))))"
        }
        return lines.isEmpty ? "" : "Took the proof's screenshots:\n" + lines.joined(separator: "\n")
    }

    /// Where a proof's files go, a folder for each proof: its screenshots, the
    /// JSON as sent and its commands' output. ~/Library/Caches/Cortland/proof-shots.
    public static func shotsDirectory(home: String = NSHomeDirectory()) -> String {
        (home as NSString).appendingPathComponent("Library/Caches/Cortland/proof-shots")
    }

    /// Keeps the JSON an agent sent, as it was, in the proof's `folder`: the
    /// file's path, or "" when it couldn't be written.
    public static func saveSent(_ json: Data, folder: String) -> String {
        let path = (folder as NSString).appendingPathComponent("proof.json")
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        return FileManager.default.createFile(atPath: path, contents: json) ? path : ""
    }
}

// MARK: - Text for people and agents

extension Proof {
    /// The card for the task log: the summary, then a line per part with its
    /// judgment; then what was asked for and is covered by no part.
    public static func cardText(_ p: Submission) -> String {
        var lines = [p.summary.simplifiedText]
        for part in p.parts {
            let asked = part.asked.simplifiedText
            let e = evidence(part)
            let mark = markOf(e)
            let detail: String
            if part.shoots {
                detail = (part.steps.count == 1 ? "1 step in a browser" : "\(part.steps.count) steps in a browser")
                    + " → " + ranText(part)
            } else if part.runs {
                detail = "$ \(part.run.simplifiedText) → \(ranText(part))"
            } else if e == .unverified {
                lines.append("\(mark) \(asked): not proved")
                continue
            } else {
                detail = "\(part.proof.simplifiedText) (\(part.kind))"
            }
            lines.append("\(mark) \(asked): \(detail) (\(evidenceText(e)))")
        }
        for (i, by) in coverage(p.asked, p.parts).enumerated() where by.isEmpty {
            lines.append("✗ \(p.asked[i].simplifiedText): asked for, no part shows it")
        }
        return lines.joined(separator: "\n")
    }

    /// For the agent as it sends proof: each part that can't be verified
    /// however it runs, and why.
    public static func hints(_ p: Submission) -> [String] {
        var out: [String] = []
        for part in p.parts {
            let asked = quoted(part.asked.simplifiedText)
            if part.runs {
                if !part.expect.set || part.expect.contains.isEmpty {
                    out.append("\(asked): Cortland runs it but has nothing to check the output against; add \"expect\": {\"contains\": [\"<text it must print>\"]} to make it verified")
                    continue
                }
                if !part.expect.contains.contains(where: { !part.run.contains($0) }) {
                    out.append("\(asked): every text in \"contains\" is in the command itself, so its output can't verify it")
                }
            } else if part.shoots {
                var as_ = part
                as_.ran = Ran(state: "passed")
                var counts = false
                var why = ""
                for a in assertions(as_) {
                    if a.counts { counts = true } else if why.isEmpty { why = a.why }
                }
                if !counts {
                    out.append(why.isEmpty
                               ? "\(asked): no \"expect\" or \"gone\" step, so the screenshots are shown, not checked"
                               : "\(asked): its expect doesn't count: \(why)")
                }
            } else if !part.proof.trimmedText.isEmpty {
                out.append("\(asked): a \(part.kind) part is your word only; give a command to run with \"expect\", or steps with \"expect\", to make it verified")
            }
        }
        return out
    }

    static func isoText(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: date)
    }

    /// What a supervising agent reads of a worker's proof (`workers[].proof`
    /// in `task_status`): the same judgments the card shows, as data.
    public static func results(_ p: Submission) -> JSONObject {
        var counts: JSONObject = ["parts": .number(Double(p.parts.count))]
        for e in Evidence.allCases { counts[e.rawValue] = .number(0) }
        let cover = coverage(p.asked, p.parts)
        var coversOf = [[JSONValue]](repeating: [], count: p.parts.count)
        var asked: [JSONValue] = []
        var missing = 0
        for (r, requirement) in p.asked.enumerated() {
            var state = "missing"
            var by: [JSONValue] = []
            for i in cover[r] {
                by.append(.number(Double(i)))
                coversOf[i].append(.number(Double(r)))
                if proved(p.parts[i]) { state = "verified" } else if state == "missing" { state = "weak" }
            }
            if by.isEmpty { missing += 1 }
            asked.append(.object(["requirement": .string(requirement), "state": .string(state), "parts": .array(by)]))
        }
        counts["missing"] = .number(Double(missing))

        var parts: [JSONValue] = []
        var anyFailed = false, anyPending = false, allVerified = !p.parts.isEmpty
        for (i, part) in p.parts.enumerated() {
            let e = evidence(part)
            counts[e.rawValue] = .number((counts[e.rawValue]?.doubleValue ?? 0) + 1)
            anyFailed = anyFailed || e == .failed
            anyPending = anyPending || e == .pending
            allVerified = allVerified && e == .verified
            let cortland = part.runs || part.shoots
            var o: JSONObject = [
                "asked": .string(part.asked.trimmedText),
                "kind": .string(part.kind.isEmpty ? "note" : part.kind),
                "source": .string(cortland ? "cortland" : "agent"),
                "claim": .string(part.proof.trimmedText),
                "outcome": .string(e.rawValue),
                "covers": .array(coversOf[i]),
            ]
            if part.runs {
                o["run"] = .string(part.run)
                if part.expect.set { o["expect"] = .object(expectToJSON(part.expect)) }
            }
            if part.shoots { o["steps"] = .array(part.steps.map { .string(stepText($0)) }) }
            if cortland {
                let ran = part.ran
                o["state"] = .string(ran.state)
                o["status"] = .string(ranText(part))
                if part.runs && ran.exitCode >= 0 { o["exit_code"] = .number(Double(ran.exitCode)) }
                if ran.durationMs > 0 { o["duration_ms"] = .number(Double(ran.durationMs)) }
                if !ran.note.isEmpty { o["error"] = .string(ran.note) }
                if ran.failedStep >= 0 { o["failed_step"] = .number(Double(ran.failedStep)) }
                if !ran.output.isEmpty { o["output"] = .string(ran.output) }
                if ran.cut { o["cut"] = .bool(true) }
                if !ran.shots.isEmpty {
                    o["shots"] = .array(ran.shots.map {
                        .object(["label": .string($0.label), "path": .string($0.path), "failure": .bool($0.failure)])
                    })
                }
            }
            o["assertions"] = .array(assertions(part).map {
                .object(["what": .string($0.what), "state": .string($0.state), "counts": .bool($0.counts),
                         "why": .string($0.why)])
            })
            parts.append(.object(o))
        }
        // With no checklist nothing says the parts are everything asked, so all
        // of them verified is still only "as far as shown": needs_a_look.
        let outcome = anyFailed ? "failed" : anyPending ? "pending"
            : allVerified && missing == 0 && !p.asked.isEmpty ? "verified" : "needs_a_look"
        var out: JSONObject = [
            "summary": .string(p.summary),
            "outcome": .string(outcome),
            "counts": .object(counts),
            "coverage": .string(p.asked.isEmpty ? "unknown" : "known"),
            "asked_from": .string(p.askedFrom),
            "asked": .array(asked),
            "parts": .array(parts),
        ]
        if let at = p.at {
            out["at"] = .string(isoText(at))
            out["atMs"] = .number(Double(p.atMs))
        }
        if !p.site.isEmpty { out["site"] = .string(p.site) }
        return out
    }

    /// A task worker's stored proof as results(), with the person's checklist
    /// from the task.
    public static func workerResults(_ o: JSONObject, request: String, part: String, soleWorker: Bool) -> JSONObject {
        var p = stored(o)
        (p.asked, p.askedFrom) = askedFor(request: request, part: part, soleWorker: soleWorker)
        return results(p)
    }

    /// What good proof is, for every text that asks an agent for it.
    public static let guidance =
        "Prove the outcome, not that you did the work: run what you changed and show what it does now. If people use "
        + "it in a browser, use screenshot steps with an expect. If you changed a value, config or copy, show the new "
        + "value and where it came from. Every claim in the summary needs a part that supports it. Searching the "
        + "source (grep), git status or git diff --stat alone doesn't prove that anything works."

    /// The mail that asks a worker once for proof.
    /// Two lines: a program that reads its terminal by the line gets at most
    /// 1024 bytes of one, and nothing after a longer one.
    public static let askText =
        "You changed files and sent no proof. Run cortland-ctl proof once, with JSON on stdin: "
        + "{\"summary\": \"<one sentence: what you did>\", \"parts\": [{\"asked\": \"<a part of the request, in the "
        + "person's words>\", \"proof\": \"<how it's shown to work, empty if you couldn't>\", \"kind\": "
        + "\"test|command|note|screenshot\"}]}. For a command, add \"run\": \"<shell command>\" and \"expect\": "
        + "{\"exit\": 0, \"contains\": [\"<text the output must show>\"]}: Cortland runs it in your checkout and checks "
        + "it. For a website, add \"steps\": [{\"open\": \"/\"}, {\"type\": \"Ada\", \"into\": \"#name\"}, "
        + "{\"click\": \"text=Save\"}, {\"reload\": true}, {\"expect\": \"#name\", \"value\": \"Ada\"}, "
        + "{\"shot\": \"Saved\"}] and Cortland starts the site, runs them and checks each expect. Only a part whose "
        + "expected result Cortland checked counts as verified; a note, a command without expect or a screenshot "
        + "without expect is shown, not trusted. List every part of the request, including ones you couldn't "
        + "prove.\n" + ProofFolder.instruction + " " + guidance + " This is the only time Cortland asks."

    /// Why `cortland-ctl proof` is refused from a queue item's worker or reviewer.
    public static let queueRefusalText =
        "proof isn't for queue items: the queue runs the repository's checks when you report, and its reviewer and "
        + "the person review the result. Save evidence in the item's evidence folder and cite it in cortland-ctl report."

    /// The task log's note when proof is set aside.
    public static let setAsideText =
        "Set its proof aside: it was for the work before this message. It needs to send proof again."
}
