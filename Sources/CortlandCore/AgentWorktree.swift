import Darwin
import Foundation

/// git, run by cortlandd outside any sandbox, to write a branch an agent may
/// have written into a worktree: nothing the branch supplies may run. The rule
/// is Cortland for Linux's (`worktree::safeCheckoutArgs`, docs/queue.md there).
///
/// `SandboxedGit` takes more care, but only in a checkout a sandboxed agent
/// works in. These commands run in the person's own, where Git LFS and their
/// hooks have to go on working.
///
/// - Git LFS's, git-crypt's and `cat` are the only filters that run, and not
///   when the program is in the checkout or its worktrees. A file that uses
///   another is never written unfiltered: the command is refused.
/// - A hooks folder in those places is off, and so is one with a link into
///   them. A hook git's config defines runs only when it's one program elsewhere.
/// - Refused too: config read from a file in those places, but the
///   repository's own, and anything git can't answer.
public enum AgentWorktree {
    public enum Hooks {
        /// None of the branch's, but the person's own.
        case persons
        case none
        /// As git has them: no sandboxed agent wrote the branch.
        case all
    }

    /// The options for `git worktree add`, run in `root`, that makes `path`
    /// from `commit`: on `branch`, made yet or not, or detached (nil).
    public static func addOptions(root: String, path: String, branch: String?, commit: String,
                                  hooks: Hooks = .persons) -> Result<[String], Refusal> {
        let off = hooks == .none ? noHooksFolder : []
        if SandboxedGit.guards(root) { return .success(off) }
        return answer {
            var views = [try Config(in: root)]
            // git reads the config where it's run, then as the new worktree has it.
            var future: FutureGitDir?
            defer { future?.remove() }
            if views[0].entries.contains(where: { $0.section == "includeif" || $0.key == "attr.tree" }) {
                future = try FutureGitDir(root: root, path: path, branch: branch, commit: commit)
                views.append(try Config(in: root, options: future!.options))
            }
            return try options(views, places: Places(root: root, worktree: path), hooks: hooks) { config, off in
                let found = try run(root, ["rev-parse", "--verify", "--quiet", commit + "^{commit}"])
                if found.status == 1 { return }  // no commit yet, so no files
                guard found.status == 0 else { throw Refusal("couldn't find the commit \(commit)") }
                try refuseFiltered(config, off, commit: found.text, worktree: path, existing: false)
            }
        }
    }

    /// The options for `git merge --ff-only commit` in the worktree at `path`.
    public static func fastForwardOptions(worktree path: String, commit: String) -> Result<[String], Refusal> {
        if SandboxedGit.guards(path) { return .success([]) }
        return answer {
            try options([Config(in: path)], places: Places(root: path, worktree: path), hooks: .persons) { config, off in
                try refuseFiltered(config, off, commit: commit, worktree: path, existing: true)
            }
        }
    }

    private static let noHooksFolder = ["-c", "core.hooksPath=/dev/null"]

    /// Why the command mustn't run. Nothing was changed.
    public struct Refusal: Error {
        public let why: String
        init(_ why: String) { self.why = why }
    }

    private static func answer(_ work: () throws -> [String]) -> Result<[String], Refusal> {
        do { return .success(try work()) } catch { return .failure(error as? Refusal ?? Refusal("\(error)")) }
    }

    /// `views`: git's config, each way the command reads it. `check` gets the
    /// last, and the filters that are off.
    private static func options(_ views: [Config], places: Places, hooks: Hooks,
                                check: (Config, [String]) throws -> Void) throws -> [String] {
        var filtersOff: Set<String> = [], hooksOff: Set<String> = [], folderIsSafe = hooks != .none
        for view in views {
            if let file = try view.fileAnAgentCanWrite(places) {
                throw Refusal("git would read config from \(file), which an agent can write, so Cortland doesn't run it. Run it in a terminal.")
            }
            // Of a setting made twice, the last counts.
            var filters: [String: (name: String, safe: Bool)] = [:], commands: [String: Bool] = [:]
            for entry in view.entries {
                if entry.section == "filter", ["clean", "smudge", "process"].contains(entry.name) {
                    filters[entry.key] = (entry.sub, entry.value.isEmpty || isKnownFilter(entry.name, entry.value, places))
                } else if entry.section == "hook", entry.name == "command", hooks != .all {
                    commands[entry.sub] = hooks == .persons && entry.value.range(of: "^/[A-Za-z0-9_@%+:,./-]+$", options: .regularExpression) != nil
                        && !places.hold(entry.value)
                }
            }
            filtersOff.formUnion(filters.values.filter { !$0.safe }.map(\.name))
            hooksOff.formUnion(commands.filter { !$0.value }.keys)
            if hooks == .persons, !view.hooksFolderIsSafe(places) { folderIsSafe = false }
        }
        var out = folderIsSafe ? [] : noHooksFolder
        for name in hooksOff.sorted() + filtersOff.sorted() where name.contains("=") {
            throw Refusal("git's config has a filter or hook named \"\(name)\", which Cortland can't turn off. Run it in a terminal.")
        }
        for name in hooksOff.sorted() { out += ["-c", "hook.\(name).enabled=false"] }
        for name in filtersOff.sorted() {
            // Required, with nothing to run: git fails rather than write a file unfiltered.
            for (key, value) in [("clean", ""), ("smudge", ""), ("process", ""), ("required", "true")] {
                out += ["-c", "filter.\(name).\(key)=\(value)"]
            }
        }
        if !filtersOff.isEmpty { try check(views[views.count - 1], filtersOff.sorted()) }
        return out
    }

    // MARK: - Filters

    /// Whether a filter's command is one Git LFS or git-crypt installs, or
    /// `cat`. No other is judged: `python3 -m tool` loads code from the
    /// checkout without looking like it.
    private static func isKnownFilter(_ key: String, _ command: String, _ places: Places) -> Bool {
        if command == "cat" { return key != "process" && places.findOutside("cat") }
        let known = ["git-lfs": ["clean": ["clean -- %f"], "smudge": ["smudge -- %f", "smudge --skip -- %f"],
                                 "process": ["filter-process", "filter-process --skip"]],
                     "git-crypt": ["clean": ["clean"], "smudge": ["smudge"]]]
        let pattern = #"^("[^"$`\\!]+"|'[^'!]+'|[A-Za-z0-9_@%+:,./-]+) "#
        guard let match = command.range(of: pattern, options: .regularExpression) else { return false }
        let program = command[match].dropLast().trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        let tool = (program as NSString).lastPathComponent
        guard known[tool]?[key]?.contains(String(command[match.upperBound...])) == true else { return false }
        return program == tool ? places.findOutside(tool) : program.hasPrefix("/") && !places.hold(program)
    }

    /// Throws when a file the command could write uses a filter in `off`.
    /// `existing`: it runs in the worktree, whose own files count too.
    private static func refuseFiltered(_ config: Config, _ off: [String], commit: String, worktree: String, existing: Bool) throws {
        func ask(_ options: [String], _ arguments: [String], input: Data = Data()) throws -> Data {
            let git = try run(config.folder, options + arguments, input: input, timeout: 300)
            guard git.status == 0 else { throw Refusal("couldn't tell which git filters its files use: \(git.error)") }
            return git.output
        }
        var files = Data()
        for entry in try ask(config.options, ["ls-tree", "-r", "-z", "--full-tree", commit]).split(separator: 0) {
            // "100644 blob <id>\t<file>": no filter is run for a link or a submodule.
            guard entry.starts(with: Data("100".utf8)), let tab = entry.firstIndex(of: 9) else { continue }
            files += entry[(tab + 1)...] + [0]
        }
        if existing { files += try ask(config.options, ["ls-files", "-z", "--full-name", ":/"]) }
        guard !files.isEmpty else { return }

        // check-attr wants a work tree that's there: the checkout stands in for a new one.
        var options = config.options
        if !options.isEmpty { options.append("--work-tree=" + config.folder) }
        if let file = config.entries.last(where: { $0.key == "core.attributesfile" })?.value, !file.isEmpty {
            let isRelative = !["/", "~", "%(", ":("].contains { file.hasPrefix($0) }
            options += ["-c", "core.attributesFile=" + (isRelative ? worktree + "/" + file : file)]
        }
        // The commits whose .gitattributes count; nil for those git would take by itself.
        var sources: [String?] = [commit]
        if existing { sources += [nil, "HEAD"] } else if config.entries.contains(where: { $0.key == "attr.tree" })
            || ProcessInfo.processInfo.environment["GIT_ATTR_SOURCE"] != nil { sources.append(nil) }
        var filter = "", users: [String] = []
        for source in sources {
            let said = try ask(options, ["check-attr", "-z", "--stdin"] + (source.map { ["--source=" + $0] } ?? []) + ["filter"], input: files)
            let parts = said.split(separator: 0, omittingEmptySubsequences: false)  // file, "filter", its value
            guard parts.count % 3 == 1 else { throw Refusal("couldn't tell which git filters its files use") }
            for i in stride(from: 0, to: parts.count - 1, by: 3) {
                let value = String(decoding: parts[i + 2], as: UTF8.self), file = String(decoding: parts[i], as: UTF8.self)
                guard off.contains(value), filter.isEmpty || value == filter, !users.contains(file) else { continue }
                filter = value
                users.append(file)
                if users.count > 5 { break }
            }
        }
        if users.isEmpty { return }
        throw Refusal(users.prefix(5).joined(separator: ", ") + (users.count > 5 ? " and others" : "")
            + " use the git filter \"\(filter)\", which Cortland doesn't run on a branch an agent can write. Run it in a terminal.")
    }

    // MARK: - Where an agent can write

    private struct Places {
        /// The checkout, its worktrees and the folder they go in, and the git directory.
        private var folders: [String] = []
        private var identities: Set<[UInt64]> = []
        /// The git directory.
        let common: String

        init(root: String, worktree: String) throws {
            let git = try run(root, ["rev-parse", "--path-format=absolute", "--git-common-dir"])
            guard git.status == 0, git.text.hasPrefix("/") else { throw Refusal("couldn't find the repository's git directory") }
            common = Sandbox.realPath(git.text)
            let list = try run(root, ["worktree", "list", "--porcelain", "-z"])
            guard list.status == 0 else { throw Refusal("couldn't list the repository's worktrees: \(list.error)") }
            let checkouts = [root, Sandbox.checkout(of: common)]
            let others = list.output.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
                .filter { $0.hasPrefix("worktree ") }.map { String($0.dropFirst("worktree ".count)) }
            for path in [common, worktree] + others + checkouts + checkouts.map({ Sandbox.realPath($0) + ".worktrees" }) {
                let folder = Sandbox.realPath(path)
                folders.append(folder)
                if let identity = Self.identity(folder) { identities.insert(identity) }
            }
        }

        private static func identity(_ path: String) -> [UInt64]? {
            var info = stat()
            return lstat(path, &info) == 0 ? [UInt64(UInt32(bitPattern: info.st_dev)), UInt64(info.st_ino)] : nil
        }

        /// As a disk where case doesn't matter compares them.
        private static func folded(_ path: String) -> String { path.precomposedStringWithCanonicalMapping.lowercased() }
        private static func isWithin(_ path: String, _ folder: String) -> Bool { Sandbox.isWithin(folded(path), folded(folder)) }

        /// Whether `path`, with no links in it, is in one of them: by name, or
        /// by what's there, as a folder can have more than one name.
        private func inside(_ path: String) -> Bool {
            if folders.contains(where: { Self.isWithin(path, $0) }) { return true }
            var at = path
            while at != "/", !at.isEmpty {
                if let identity = Self.identity(at), identities.contains(identity) { return true }
                at = (at as NSString).deletingLastPathComponent
            }
            return false
        }

        /// The repository's own hooks, which no sandbox can write.
        private func isOwnHooks(_ path: String) -> Bool { Self.isWithin(path, common + "/hooks") }

        /// So are these of its config files.
        private func isOwnConfig(_ path: String) -> Bool {
            let path = Self.folded(path), common = Self.folded(common)
            if [common + "/config", common + "/config.worktree"].contains(path) { return true }
            let parts = path.dropFirst(common.count).split(separator: "/")
            return path.hasPrefix(common + "/worktrees/") && parts.count == 3 && parts[2] == "config.worktree"
        }

        /// Where `path` leads, there now or not; nil when an agent could
        /// change that. `hooks`: a link in the repository's own hooks isn't its to change.
        private func leads(_ path: String, hooks: Bool = false) -> String? {
            var left = path.split(separator: "/").map(String.init), at = "", links = 0
            while !left.isEmpty {
                let part = left.removeFirst()
                if part == "." { continue }
                if part == ".." {
                    // Out of a folder that could become a link to anywhere.
                    if inside(at), !folders.contains(at), !Self.isWithin(at, common) { return nil }
                    at = at.isEmpty ? "" : (at as NSString).deletingLastPathComponent
                    if at == "/" { at = "" }
                    continue
                }
                let next = at + "/" + part
                var info = stat()
                guard lstat(next, &info) == 0, info.st_mode & S_IFMT == S_IFLNK else {
                    at = next
                    continue
                }
                links += 1
                // The sandbox keeps a checkout's .git link as it is.
                let isDotGit = Sandbox.realPath(next) == common && part == ".git"
                if inside(next), !isDotGit, !(hooks && isOwnHooks(next)) { return nil }
                guard links <= 40, let to = try? FileManager.default.destinationOfSymbolicLink(atPath: next) else { return nil }
                if to.hasPrefix("/") { at = "" }
                left = to.split(separator: "/").map(String.init) + left
            }
            return at.isEmpty ? "/" : at
        }

        /// Whether an agent could choose what's at `path`, there now or not.
        func hold(_ path: String) -> Bool {
            guard let at = leads(path) else { return true }
            return inside(at) && !isOwnConfig(at)
        }

        /// Whether the hooks in `folder` may run: neither it nor any of them is
        /// an agent's, or a link to something that is.
        func hooksAreSafe(_ folder: String) -> Bool {
            func isSafe(_ path: String) -> String? {
                leads(path, hooks: true).flatMap { inside($0) && !isOwnHooks($0) ? nil : $0 }
            }
            guard let at = isSafe(folder) else { return false }
            for name in (try? FileManager.default.contentsOfDirectory(atPath: at)) ?? [] {
                // A hook's name has no dot: not pre-commit.sample, or a library.
                if name.range(of: "^[A-Za-z0-9-]+$", options: .regularExpression) != nil, isSafe(at + "/" + name) == nil { return false }
            }
            return true
        }

        /// Whether `name` is found on PATH where no agent could have put it.
        func findOutside(_ name: String) -> Bool {
            for folder in (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":", omittingEmptySubsequences: false) {
                let program = folder + "/" + name
                if !folder.hasPrefix("/") || hold(program) { return false }
                if FileManager.default.isExecutableFile(atPath: program), !Sandbox.isFolder(program) { return true }
            }
            return true  // nowhere: git fails to run it
        }
    }

    // MARK: - git's config

    private struct Entry {
        /// Absolute; "" when it's from no file (the environment).
        var file = ""
        /// Lower case, as is `name`.
        var section = "", sub = "", name = "", value = ""
        var key: String { sub.isEmpty ? section + "." + name : section + "." + sub + "." + name }
    }

    /// git's config as a command in `folder` with `options` reads it.
    private struct Config {
        let folder: String, options: [String]
        private(set) var entries: [Entry] = []

        init(in folder: String, options: [String] = []) throws {
            self.folder = folder
            self.options = options
            let git = try run(folder, options + ["config", "--list", "--show-origin", "-z"])
            let parts = git.output.split(separator: 0, omittingEmptySubsequences: false).dropLast().map { String(decoding: $0, as: UTF8.self) }
            guard git.status == 0, parts.count % 2 == 0 else { throw Refusal("couldn't read git's config: \(git.error)") }
            for i in stride(from: 0, to: parts.count, by: 2) {
                var entry = Entry()
                if parts[i].hasPrefix("file:") {
                    entry.file = String(parts[i].dropFirst(5))
                    if !entry.file.hasPrefix("/") { entry.file = folder + "/" + entry.file }
                }
                let key = parts[i + 1].prefix { $0 != "\n" }
                entry.value = String(parts[i + 1].dropFirst(key.count + 1))
                guard let first = key.firstIndex(of: "."), let last = key.lastIndex(of: ".") else { continue }
                entry.section = key[..<first].lowercased()
                entry.name = key[key.index(after: last)...].lowercased()
                if first < last { entry.sub = String(key[key.index(after: first)..<last]) }
                entries.append(entry)
            }
        }

        /// A path as config has it; nil for one only git could tell.
        private static func expanded(_ path: String) -> String? {
            if path.hasPrefix("~/") {
                return (ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()) + path.dropFirst()
            }
            return path.isEmpty || ["~", "%(", ":("].contains { path.hasPrefix($0) } ? nil : path
        }

        /// Without its "..", for people to read.
        private static func tidied(_ path: String) -> String {
            "/" + path.split(separator: "/").reduce(into: [Substring]()) { parts, part in
                if part == ".." { _ = parts.popLast() } else if part != "." { parts.append(part) }
            }.joined(separator: "/")
        }

        /// A file git reads config from, or would if it were there, that an agent can write.
        func fileAnAgentCanWrite(_ places: Places) throws -> String? {
            let environment = ProcessInfo.processInfo.environment
            func set(_ name: String) -> String? { environment[name].flatMap { $0.isEmpty ? nil : $0 } }
            let home = set("HOME") ?? NSHomeDirectory()
            // The person's and the system's may have nothing in them yet.
            var files = ["/etc/gitconfig"] + [set("GIT_CONFIG_SYSTEM")].compactMap { $0 }
            files += set("GIT_CONFIG_GLOBAL").map { [$0] }
                ?? [home + "/.gitconfig", (set("XDG_CONFIG_HOME") ?? home + "/.config") + "/git/config"]
            for entry in entries where !entry.file.isEmpty && !files.contains(entry.file) { files.append(entry.file) }
            for file in files where places.hold(file.hasPrefix("/") ? file : folder + "/" + file) { return Self.tidied(file) }
            for entry in entries where ["include", "includeif"].contains(entry.section) && entry.name == "path" {
                var file = Self.expanded(entry.value)
                if let path = file, !path.hasPrefix("/") {
                    file = entry.file.isEmpty ? nil : (entry.file as NSString).deletingLastPathComponent + "/" + path
                }
                if let file, !places.hold(file) { continue }
                if try entry.section == "include" || isMet(entry.sub, places) {
                    return file.map(Self.tidied) ?? entry.value
                }
            }
            return nil
        }

        /// Whether an `includeIf` holds here, asked of git: with it, the
        /// repository's own config is read once more. True when that can't tell.
        private func isMet(_ condition: String, _ places: Places) throws -> Bool {
            if condition.contains("=") || condition.contains(":./") { return true }
            func count(_ more: [String]) throws -> Int? {
                let git = try run(folder, options + more + ["config", "--get-all", "core.repositoryformatversion"])
                return git.status == 0 ? git.output.split(separator: 10).count : nil
            }
            guard let before = try count([]), let after = try count(["-c", "includeIf.\(condition).path=\(places.common)/config"]) else { return true }
            return after > before
        }

        func hooksFolderIsSafe(_ places: Places) -> Bool {
            guard let entry = entries.last(where: { $0.key == "core.hookspath" }) else { return places.hooksAreSafe(places.common + "/hooks") }
            // A relative one is from the top of the worktree.
            guard let path = Self.expanded(entry.value), path.hasPrefix("/") else { return false }
            return places.hooksAreSafe(path)
        }
    }

    /// The git directory `worktree add` would make, with only what git needs
    /// to read config there as it will once the worktree is. It has no
    /// `gitdir` file, so `git worktree list` doesn't show it, and `prune` clears
    /// away one a crash left. No branch or worktree is made.
    private struct FutureGitDir {
        /// One at a time, so each gets the name git would pick.
        private static let lock = NSLock()
        private let folder: String
        /// The folders made for it, to remove if they're empty.
        private let made: [String]
        /// Runs git as in the new worktree.
        let options: [String]

        init(root: String, path: String, branch: String?, commit: String) throws {
            let failed = Refusal("couldn't read git's config as the new worktree would have it")
            let files = FileManager.default
            func ask(_ arguments: [String]) throws -> String {
                let git = try run(root, arguments)
                guard git.status == 0 else { throw failed }
                return git.text
            }
            let parent = try ask(["rev-parse", "--path-format=absolute", "--git-common-dir"]) + "/worktrees"
            let head = try branch.map { "refs/heads/" + $0 } ?? ask(["rev-parse", "--verify", commit + "^{commit}"])
            let own = try ask(["rev-parse", "--path-format=absolute", "--git-path", "config.worktree"])
            Self.lock.lock()
            // git wants the folder the worktree goes in to be there.
            let made = [parent, (path as NSString).deletingLastPathComponent].filter { mkdir($0, 0o777) == 0 }
            var folder = "", number = 0
            func undo() {
                if !folder.isEmpty { try? files.removeItem(atPath: folder) }
                for folder in made { rmdir(folder) }
                Self.lock.unlock()
            }
            do {
                let name = parent + "/" + (path as NSString).lastPathComponent
                while folder.isEmpty {
                    let next = number == 0 ? name : name + String(number)
                    if mkdir(next, 0o777) == 0 { folder = next } else if errno != EEXIST || number > 1000 { throw failed }
                    number += 1
                }
                try ((branch == nil ? "" : "ref: ") + head + "\n").write(toFile: folder + "/HEAD", atomically: false, encoding: .utf8)
                try "../..\n".write(toFile: folder + "/commondir", atomically: false, encoding: .utf8)
                // git copies this one to a new worktree.
                if files.fileExists(atPath: own) { try files.copyItem(atPath: own, toPath: folder + "/config.worktree") }
                options = ["--git-dir=" + folder, "--work-tree=" + path]
                // Whether git takes it for what it's meant to be.
                guard try ask(options + (branch == nil ? ["rev-parse", "--verify", "HEAD"] : ["symbolic-ref", "HEAD"])) == head else { throw failed }
            } catch {
                undo()
                throw failed
            }
            self.folder = folder
            self.made = made
        }

        func remove() {
            try? FileManager.default.removeItem(atPath: folder)
            for folder in made { rmdir(folder) }
            Self.lock.unlock()
        }
    }

    // MARK: - Asking git

    private struct Answer {
        var status: Int32
        var output: Data
        var error: String
        var text: String { String(decoding: output, as: UTF8.self).trimmingCharacters(in: .newlines) }
    }

    /// Only for questions that run nothing. Blocks.
    private static func run(_ folder: String, _ arguments: [String], input: Data = Data(), timeout: TimeInterval = 30) throws -> Answer {
        let process = Process(), stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        process.executableURL = URL(fileURLWithPath: SandboxedGit.executable)
        process.arguments = ["-c", "core.fsmonitor=false"] + arguments
        process.currentDirectoryURL = URL(fileURLWithPath: folder)
        var environment = ProcessInfo.processInfo.environment.merging(["GIT_TERMINAL_PROMPT": "0", "GIT_OPTIONAL_LOCKS": "0"]) { $1 }
        SandboxedGit.readRealCommits(&environment)
        process.environment = environment
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        final class Box: @unchecked Sendable { var data = Data() }
        let output = Box(), error = Box(), done = DispatchGroup(), exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do { try process.run() } catch { throw Refusal("couldn't run git: \(error.localizedDescription)") }
        for (pipe, box) in [(stdout, output), (stderr, error)] {
            DispatchQueue.global(qos: .utility).async(group: done) { box.data = pipe.fileHandleForReading.readDataToEndOfFile() }
        }
        // git may end without reading it all: an error, not a signal.
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        DispatchQueue.global(qos: .utility).async(group: done) {
            try? stdin.fileHandleForWriting.write(contentsOf: input)
            try? stdin.fileHandleForWriting.close()
        }
        let ended = exited.wait(timeout: .now() + timeout) == .success
        if !ended {
            kill(process.processIdentifier, SIGKILL)
            exited.wait()
        }
        done.wait()
        guard ended else { throw Refusal("git \(arguments.first { !$0.hasPrefix("-") } ?? "") timed out") }
        return Answer(status: process.terminationReason == .exit ? process.terminationStatus : -1, output: output.data,
                      error: String(decoding: error.data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
