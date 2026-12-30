import Foundation

/// What an agent is doing right now, in one of a few plain phrases ("Running
/// tests"), from what its hooks already tell cortland-agent-status. As
/// cortland-linux's src/agentactivity.h (its docs/protocol.md §7.6).
///
/// The helper turns a tool call into a kind here, before anything is sent: the
/// command, the file's path and the prompt stay in the hook, as they can hold
/// secrets. cortlandd keeps a Tracker per session, in memory; only when tests
/// ran is written down (an item's timeline).
public enum AgentActivity {
    /// What matters most first: a turn that waits for several shows the first.
    public enum Kind: String, CaseIterable, Sendable {
        case tests, build, read, edit, command, tool, thinking

        public var phrase: String {
            switch self {
            case .tests: return "Running tests"
            case .build: return "Building"
            case .read: return "Reading the code"
            case .edit: return "Editing files"
            case .command: return "Running a command"
            case .tool: return "Using a tool"
            case .thinking: return "Thinking"
            }
        }

        /// A queue item's row says it too, not only its drawer. The rest
        /// change too often.
        public var onRows: Bool { self == .tests || self == .build }
    }

    /// The `agent_status` keys that carry it. With `activityOnlyKey` the
    /// terminal has the status already.
    public static let key = "activity"
    public static let activityOnlyKey = "activity_only"

    static let maxId = 128

    /// What a hook says: all that leaves it.
    public struct Report: Equatable, Sendable {
        /// `turn`: a prompt, or agy's next model call. `wait`: the turn ended,
        /// but a background command still runs.
        public enum Event: String, Sendable { case turn, start, end, wait }

        public var event: Event
        public var kind: Kind?
        /// The agent's own opaque ids for the call, and for its subagent.
        public var id = ""
        public var agent = ""
        /// The command went to the background, or would after so long.
        public var background = false
        public var asyncMs: Double?
        /// How long it took, by the agent's own count.
        public var ms: Double?

        public init(_ event: Event, _ kind: Kind? = nil, id: String = "", agent: String = "", background: Bool = false,
                    asyncMs: Double? = nil, ms: Double? = nil) {
            self.event = event
            self.kind = kind
            self.id = String(id.prefix(maxId))
            self.agent = String(agent.prefix(maxId))
            self.background = background
            self.asyncMs = asyncMs
            self.ms = ms
        }

        /// As `agent_status`'s `activity`.
        public var json: [String: Any] {
            var o: [String: Any] = ["event": event.rawValue]
            if let kind { o["kind"] = kind.rawValue }
            if !id.isEmpty { o["id"] = id }
            if !agent.isEmpty { o["agent"] = agent }
            if background { o["background"] = true }
            if let asyncMs { o["async_ms"] = asyncMs }
            if let ms { o["ms"] = ms }
            return o
        }
    }

    // MARK: - In the hook

    /// What a hook's payload says, or nil when it says nothing of a tool or a
    /// turn, and for Codex: Cortland has no hook for the end of its tools, so
    /// what it started would be shown long after. `busy`: the turn goes on,
    /// though this is its Stop (a background command still runs).
    public static func report(payload: [String: Any], busy: Bool, home: String) -> Report? {
        func str(_ o: [String: Any], _ k: String) -> String { o[k] as? String ?? "" }
        let agy = payload["hookEventName"] != nil
        if !agy, payload["turn_id"] != nil { return nil }  // Codex
        let directory = str(payload, "cwd")
        var agent = str(payload, "agent_id")
        if agy {
            let root = str(payload, "rootConversationId"), own = str(payload, "conversationId")
            if !root.isEmpty, root != own { agent = own }
        }

        let event = str(payload, agy ? "hookEventName" : "hook_event_name")
        switch event {
        case "UserPromptSubmit", "PreInvocation":
            return Report(.turn, agent: agent)
        case "Stop":
            guard busy else { return nil }
            // Claude Code lists what still runs; agy doesn't.
            let kinds = (payload["background_tasks"] as? [[String: Any]] ?? [])
                .filter { str($0, "type") == "shell" && str($0, "status") == "running" }
                .map { shellKind(str($0, "command"), directory: directory, home: home) }
            return Report(.wait, Kind.allCases.first(where: kinds.contains), agent: agent)
        case "PreToolUse", "PostToolUse", "PostToolUseFailure":
            break
        default:
            return nil
        }

        let call = payload["toolCall"] as? [String: Any] ?? [:]
        let tool = agy ? str(call, "name") : str(payload, "tool_name")
        let arguments = (agy ? call["args"] : payload["tool_input"]) as? [String: Any] ?? [:]
        guard !tool.isEmpty, let kind = toolKind(tool, command: str(arguments, agy ? "CommandLine" : "command"),
                                                 directory: directory, home: home) else { return nil }
        let id = agy ? str(call, "id") : str(payload, "tool_use_id")
        if event == "PreToolUse" { return Report(.start, kind, id: id, agent: agent) }
        // Went to the background: it ended for the agent, not for the command.
        let background = arguments["run_in_background"] as? Bool == true || arguments["IsDaemon"] as? Bool == true
            || !str(payload["tool_response"] as? [String: Any] ?? [:], "backgroundTaskId").isEmpty
        return Report(.end, kind, id: id, agent: agent, background: background,
                      // agy moves a command that takes longer than this there.
                      asyncMs: arguments["WaitMsBeforeAsync"] as? Double,
                      // Claude Code's own count, without the wait for a permission.
                      ms: payload["duration_ms"] as? Double)
    }

    private static func toolKind(_ tool: String, command: String, directory: String, home: String) -> Kind? {
        switch tool {
        // Its subagents' own tools say what goes on.
        case "Task", "Agent", "spawn_agent", "invoke_subagent":
            return nil
        case "Bash", "PowerShell", "run_command", "shell", "exec_command":
            return shellKind(command, directory: directory, home: home)
        case "Read", "Grep", "Glob", "LS", "NotebookRead", "LSP", "read_file", "view_file", "grep_search", "list_dir",
             "find_by_name":
            return .read
        case "Edit", "Write", "MultiEdit", "NotebookEdit", "apply_patch", "edit_file", "write_file", "write_to_file",
             "replace_file_content":
            return .edit
        default:
            return .tool
        }
    }

    /// The configured checks are read only for a command that isn't known.
    private static func shellKind(_ command: String, directory: String, home: String) -> Kind {
        let known = commandKind(command)
        return known == .command ? commandKind(command, checks: configuredChecks(directory: directory, home: home)) : known
    }

    // MARK: The repository's checks

    /// Those of the repository `directory` is in: its own verify.toml or, for a
    /// worktree without one, the main checkout's, and the person's config.toml.
    static func configuredChecks(directory: String, home: String) -> [String] {
        func text(_ path: String) -> String {
            guard let file = FileHandle(forReadingAtPath: path) else { return "" }
            defer { try? file.close() }
            return String(decoding: (try? file.read(upToCount: 256 * 1024)) ?? Data(), as: UTF8.self)
        }
        let file = "/.cortland/verify.toml"
        var out: [String] = []
        var at = (directory as NSString).standardizingPath
        for _ in 0..<40 where directory.hasPrefix("/") {
            if FileManager.default.fileExists(atPath: at + file) {
                out = checkStrings(text(at + file))
                break
            }
            var isFolder: ObjCBool = false
            if FileManager.default.fileExists(atPath: at + "/.git", isDirectory: &isFolder) {
                // A worktree's says where the main checkout is.
                if !isFolder.boolValue, let to = text(at + "/.git").components(separatedBy: "gitdir:").dropFirst().first,
                   let cut = to.range(of: "/.git/worktrees/", options: .backwards) {
                    out = checkStrings(text(to[..<cut.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines) + file))
                }
                break
            }
            if at == "/" { break }
            at = (at as NSString).deletingLastPathComponent
        }
        if !home.isEmpty { out += checkStrings(text(home + "/.config/cortland/config.toml"), tableOnly: true) }
        return out
    }

    /// The strings a verify.toml's values hold, its commands among them; with
    /// `tableOnly`, those of a config.toml's [verify] table.
    static func checkStrings(_ toml: String, tableOnly: Bool = false) -> [String] {
        var out: [String] = []
        var wanted = !tableOnly
        for line in toml.split(whereSeparator: \.isNewline) {
            if matches(line, #"^\s*\[\[?\s*[A-Za-z0-9_.\-]+\s*\]\]?\s*(#.*)?$"#) {
                let name = line.prefix { $0 != "#" }.trimmingCharacters(in: CharacterSet(charactersIn: "[] \t"))
                wanted = name == "verify" || name.hasPrefix("verify.") || (!tableOnly && ["commands", "narrow"].contains(name))
                continue
            }
            guard wanted else { continue }
            var rest = line[...]
            while let quote = rest.first {
                rest.removeFirst()
                if quote == "#" { break }
                guard quote == "\"" || quote == "'" else { continue }
                var string = ""
                while let c = rest.popFirst(), c != quote {
                    if c == "\\", quote == "\"", let escaped = rest.popFirst() { string.append(escaped) } else { string.append(c) }
                }
                if !string.allSatisfy(\.isWhitespace) { out.append(string) }
            }
        }
        return out
    }

    // MARK: A command's kind

    /// Tests and build only when the command clearly is one; else a command.
    /// `checks`: the repository's configured ones, which are tests too.
    static func commandKind(_ line: String, checks: [String] = []) -> Kind {
        lineKind(line, checks: checks, depth: 0)
    }

    private static func lineKind(_ line: String, checks: [String], depth: Int) -> Kind {
        let all = unwrapped(line)
        let kinds = all.map { simpleKind($0, depth: depth) }
        if kinds.contains(.tests) { return .tests }
        // A check that only builds is a build all the same.
        if kinds.contains(.build) { return .build }
        let isCheck = checks.contains { check in
            let part = unwrapped(check)
            guard !part.isEmpty, part.count <= all.count else { return false }
            return (0...(all.count - part.count)).contains { Array(all[$0..<($0 + part.count)]) == part }
        }
        return isCheck ? .tests : .command
    }

    private static func unwrapped(_ line: String) -> [[String]] {
        simpleCommands(line).map(unwrap).filter { !$0.isEmpty }
    }

    private static func matches(_ s: some StringProtocol, _ pattern: String) -> Bool {
        s.range(of: pattern, options: .regularExpression) != nil
    }

    private static func base(_ path: String) -> String {
        path.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? path
    }

    /// A shell command line as its simple commands, each as its words, quotes
    /// taken off. What it can't follow (a here-document's text) is left out.
    private static func simpleCommands(_ text: String) -> [[String]] {
        let line = Array(text.unicodeScalars), n = line.count
        var out: [[String]] = [], words: [String] = []
        var word = String.UnicodeScalarView()
        var inWord = false, hereDocument = false
        func endWord() {
            if inWord { words.append(String(word)) }
            word = String.UnicodeScalarView()
            inWord = false
        }
        func endCommand() {
            endWord()
            if !words.isEmpty { out.append(words) }
            words = []
        }
        var i = 0
        scan: while i < n {
            let c = line[i]
            let next = i + 1 < n ? line[i + 1] : nil
            switch c {
            case "\\":
                if let next, next != "\n" {
                    word.append(next)
                    inWord = true
                }
                i += 1
            case "'", "\"":
                inWord = true
                i += 1
                while i < n, line[i] != c {
                    if c == "\"", line[i] == "\\", i + 1 < n { i += 1 }
                    word.append(line[i])
                    i += 1
                }
            case "#" where !inWord:
                while i + 1 < n, line[i + 1] != "\n" { i += 1 }
            case "\n":
                endCommand()
                if hereDocument { break scan }
            case "<" where next == "<":
                endWord()
                hereDocument = true
                i += 1
            case "&" where next == ">" || (i > 0 && line[i - 1] == ">"):  // 2>&1, &>file
                word.append(c)
                inWord = true
            case ";", "&", "|", "(", ")":
                endCommand()
            default:
                if c.properties.isWhitespace {
                    endWord()
                } else {
                    word.append(c)
                    inWord = true
                }
            }
            i += 1
        }
        endCommand()
        return out.map(withoutRedirections)
    }

    private static func withoutRedirections(_ words: [String]) -> [String] {
        var out: [String] = []
        var skip = false
        for word in words {
            if skip {
                skip = false
            } else if matches(word, "^([0-9]*|&)[<>]") {
                skip = matches(word, "^([0-9]*|&)(<|>|>>)$")  // its target is the next word
            } else {
                out.append(word)
            }
        }
        return out
    }

    /// Takes off what only runs another command: FOO=bar, env, timeout 10m, npx…
    private static func unwrap(_ command: [String]) -> [String] {
        var w = command[...]
        /// `withValue`: the options whose value is the next word.
        func options(_ withValue: Set<String> = []) {
            while let o = w.first, o.hasPrefix("-") {
                w.removeFirst()
                if o == "--" { break }
                if withValue.contains(o) { w = w.dropFirst() }
            }
        }
        while let first = w.first {
            let name = base(first), second = w.dropFirst().first
            if matches(first, "^[A-Za-z_][A-Za-z0-9_]*=")
                || ["!", "{", "then", "do", "else", "if", "while", "time", "exec", "command", "nohup", "setsid"].contains(first) {
                w.removeFirst()
                options()
                continue
            }
            switch name {
            case "env":
                w.removeFirst()
                options(["-u", "--unset", "-C", "--chdir"])
            case "timeout", "gtimeout":
                w.removeFirst()
                options(["-k", "-s", "--kill-after", "--signal"])
                if let time = w.first, matches(time, #"^[0-9]+(\.[0-9]+)?[smhd]?$"#) { w.removeFirst() }
            case "nice", "ionice", "stdbuf", "xvfb-run":
                w.removeFirst()
                options(["-n", "-c", "-o", "-e", "-i", "-s"])
            case "caffeinate":
                w.removeFirst()
                options(["-t", "-w"])
            case "xcrun":
                w.removeFirst()
                options(["--sdk", "-sdk", "--toolchain", "-toolchain"])
            case "npx", "bunx", "pnpx":
                w.removeFirst()
                options(["-p", "--package"])
            case "uv", "poetry", "pipenv", "pdm", "hatch":
                guard second == "run" else { return Array(w) }
                w = w.dropFirst(2)
                options()
            case "bundle", "pnpm", "npm", "yarn", "mise":
                guard second == "exec" else { return Array(w) }
                w = w.dropFirst(2)
                options()
            default:
                return Array(w)
            }
        }
        return []
    }

    /// Its arguments that aren't options, nor the value of one of `withValue`.
    private static func plainArguments(_ w: [String], _ withValue: Set<String> = []) -> [String] {
        var out: [String] = []
        var skip = false
        for word in w.dropFirst() {
            if skip {
                skip = false
            } else if withValue.contains(word) {
                skip = true
            } else if !word.hasPrefix("-"), !word.hasPrefix("+") {
                out.append(word)
            }
        }
        return out
    }

    private static func task(_ names: [String], bareBuilds: Bool = false) -> Kind {
        if names.contains(where: { matches($0, "^(test|tests|check|unittest|e2e)([-_:.].*)?$") }) { return .tests }
        if names.contains(where: { matches($0, "^(all|build|compile)([-_:.].*)?$") }) { return .build }
        return bareBuilds && names.isEmpty ? .build : .command
    }

    /// A script or a program named for being tests: run-tests.sh, queue_tests.
    private static func isTestFile(_ name: String) -> Bool {
        matches(name, #"^(run[-_]?tests?|tests?|.+[-_]tests)(\.(sh|bash|py|js|rb))?$"#)
    }

    private static func simpleKind(_ w: [String], depth: Int) -> Kind {
        guard let first = w.first else { return .command }
        let name = base(first), plain = plainArguments(w)
        let sub = plain.first ?? "", second = plain.dropFirst().first ?? ""

        switch name {
        case "bash", "sh", "zsh", "dash":
            for (i, word) in w.enumerated().dropFirst() {
                if matches(word, "^-[a-z]*c$") {
                    return depth < 2 && i + 1 < w.count ? lineKind(w[i + 1], checks: [], depth: depth + 1) : .command
                }
                if !word.hasPrefix("-") { return simpleKind(Array(w[i...]), depth: depth) }
            }
            return .command
        case "cortland-ctl":
            return sub == "verify" ? .tests : .command
        case "pytest", "py.test", "tox", "nox", "jest", "vitest", "mocha", "ava", "rspec", "phpunit", "ctest", "bats", "nextest",
             "qmltestrunner", "xctest":
            return .tests
        case "playwright", "cypress", "karma", "ng":
            if sub == "test" || (name != "ng" && ["run", "start"].contains(sub)) { return .tests }
            return sub == "build" ? .build : .command
        case "node":
            return w.contains("--test") ? .tests : .command
        case "make", "gmake", "ninja":
            let targets = plainArguments(w, ["-C", "-f", "-j", "-I", "-l", "-k", "--directory", "--file"])
            return task(targets.filter { !$0.contains("=") }, bareBuilds: true)
        case "just", "task", "rake":
            return task(Array(plainArguments(w, ["-f", "-d"]).prefix(1)))
        case "npm", "pnpm", "yarn", "bun":
            var arguments = plainArguments(w, ["--prefix", "-C", "--dir", "--filter", "-F", "--cwd", "-w", "--workspace"])[...]
            if arguments.first == "t" { return .tests }
            if ["run", "run-script"].contains(arguments.first) { arguments.removeFirst() }
            return task(Array(arguments.prefix(1)))
        case "mise":
            return sub == "run" ? task(Array(plain.dropFirst().prefix(1))) : .command
        case "xcodebuild":
            let actions = plainArguments(w, ["-scheme", "-project", "-workspace", "-target", "-configuration", "-destination", "-sdk",
                                             "-arch", "-derivedDataPath", "-resultBundlePath", "-testPlan", "-xctestrun"])
            return actions.contains("test") || actions.contains("test-without-building") ? .tests : .build
        case "cargo" where ["t", "nextest"].contains(sub):
            return .tests
        case "cargo" where ["b", "check", "clippy"].contains(sub):
            return .build
        case "zig" where sub == "build":
            return second == "test" ? .tests : .build
        case "cargo", "go", "dotnet", "swift", "zig", "mix", "deno", "dart", "flutter", "bazel", "bazelisk", "meson", "composer",
             "rails", "sbt":
            if sub == "test" { return .tests }
            return ["build", "compile"].contains(sub) ? .build : .command
        case "mvn", "mvnw", "gradle", "gradlew":
            if plain.contains(where: { matches($0, "^(.*:)?(test|check|verify|connectedAndroidTest)$") }) { return .tests }
            return plain.contains { matches($0, "^(.*:)?(build|compile|package|assemble.*)$") } ? .build : .command
        case "cmake":
            return w.contains("--build") ? .build : .command
        case "docker":
            return sub == "build" || (["buildx", "compose"].contains(sub) && second == "build") ? .build : .command
        case "tsc", "gcc", "g++", "clang", "clang++", "rustc", "javac", "swiftc":
            return .build
        default:
            break
        }
        if matches(name, "^python[0-9.]*$") {
            if let m = w.firstIndex(of: "-m") {
                return m + 1 < w.count && ["pytest", "unittest", "tox", "nox"].contains(w[m + 1]) ? .tests : .command
            }
            if base(sub) == "manage.py" { return second == "test" ? .tests : .command }
            return isTestFile(base(sub)) ? .tests : .command
        }
        // A path: the repository's own script. A bare `test` is the shell's.
        if first.contains("/") {
            if isTestFile(name) { return .tests }
            if matches(name, #"^build(\.(sh|bash|py|js))?$"#) { return .build }
        }
        return .command
    }

    // MARK: - In cortlandd

    /// What one session's agent is doing, told by its hooks' reports.
    public struct Tracker: Sendable {
        /// Tests that ran (ms since 1970), or (`to` nil) that did for a time nobody can tell.
        public struct TestRun: Equatable, Sendable {
            public var from: Int64
            public var to: Int64?
            public init(from: Int64, to: Int64?) {
                self.from = from
                self.to = to
            }
        }

        public struct Doing: Equatable, Sendable {
            public var kind: Kind
            public var since: Int64
        }

        private struct Open {
            var id: String
            /// Which subagent's; empty for the agent's own.
            var stream: String
            var kind: Kind
            var since: Int64
            /// Its end may have been missed: not shown again.
            var stale = false
            /// The time includes a wait for the person.
            var asked = false
        }

        static let maxOpen = 64

        /// nil when that isn't known.
        public private(set) var doing: Doing?
        /// The tool `doing` is about, if any.
        private var shownId = ""
        private var open: [Open] = []
        /// A tool of theirs ended since their last start.
        private var streamsEnded: Set<String> = []

        public init() {}

        private mutating func show(_ kind: Kind?, _ since: Int64, id: String = "") {
            doing = kind.map { Doing(kind: $0, since: since) }
            shownId = id
        }

        private mutating func think(_ nowMs: Int64) {
            if doing?.kind != .thinking { show(.thinking, nowMs) }
        }

        /// Tools left open: their end was missed. All of them, or one stream's.
        private mutating func flush(_ stream: String? = nil) -> [TestRun] {
            let gone = open.filter { stream == nil || $0.stream == stream }
            open.removeAll { stream == nil || $0.stream == stream }
            if let stream { streamsEnded.remove(stream) } else { streamsEnded = [] }
            return gone.filter { $0.kind == .tests }.map { TestRun(from: $0.since, to: nil) }
        }

        /// The tests that turned out to have run.
        public mutating func take(_ report: Report, nowMs: Int64) -> [TestRun] {
            switch report.event {
            case .turn:
                // A subagent's: the agent's own goes on.
                if !report.agent.isEmpty { return flush(report.agent) }
                think(nowMs)
                return flush()
            case .wait:
                show(report.kind, nowMs)
                return flush()
            case .start:
                return report.kind.map { start($0, report, nowMs) } ?? []
            case .end:
                return report.kind.map { end($0, report, nowMs) } ?? []
            }
        }

        private mutating func start(_ kind: Kind, _ report: Report, _ nowMs: Int64) -> [TestRun] {
            // One of this stream's tools ended, and here is the next: any that
            // is still open most likely ended too, unheard.
            if streamsEnded.remove(report.agent) != nil {
                for i in open.indices where open[i].stream == report.agent { open[i].stale = true }
            }
            var out: [TestRun] = []
            if open.count >= Self.maxOpen {
                let oldest = open.removeFirst()
                if oldest.kind == .tests { out.append(TestRun(from: oldest.since, to: nil)) }
            }
            open.append(Open(id: report.id, stream: report.agent, kind: kind, since: nowMs))
            show(kind, nowMs, id: report.id)
            return out
        }

        private mutating func end(_ kind: Kind, _ report: Report, _ nowMs: Int64) -> [TestRun] {
            streamsEnded.insert(report.agent)
            let was = open.lastIndex {
                $0.stream == report.agent && (report.id.isEmpty ? $0.kind == kind : $0.id == report.id)
            }.map { open.remove(at: $0) }
            // Another that is still open and newer goes on being shown.
            let other = doing != nil && doing?.kind != .thinking && was != nil && shownId != was?.id
            if !other {
                // With one still open that isn't known to run, there's nothing to say.
                if open.contains(where: { !$0.stale }) { show(nil, 0) } else { think(nowMs) }
            }

            guard kind == .tests else { return [] }
            let from = was?.since ?? nowMs
            let unknown = [TestRun(from: from, to: nil)]
            if report.background { return unknown }
            if let ms = report.ms, ms >= 0, ms < Double(nowMs) { return [TestRun(from: nowMs - Int64(ms), to: nowMs)] }
            guard let was, !was.asked else { return unknown }
            if let limit = report.asyncMs, Double(nowMs - from) >= limit { return unknown }
            return [TestRun(from: from, to: nowMs)]
        }

        /// The agent needs the person: whether an open tool goes on isn't known.
        public mutating func asked() {
            for i in open.indices {
                open[i].stale = true
                open[i].asked = true
            }
            show(nil, 0)
        }

        /// Its turn ended, or it did.
        public mutating func ended() -> [TestRun] {
            show(nil, 0)
            return flush()
        }
    }
}
