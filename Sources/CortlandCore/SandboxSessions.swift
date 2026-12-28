import Darwin
import Foundation

/// Which of Claude Code's and Pi's conversations a sandboxed pane sees: its
/// workspace's, and no other project's. The rules are those of the Linux app's
/// sandboxsessions.cpp.
///
/// Both agents keep a folder per working directory, all in one parent:
/// - `~/.claude/projects/<name>`: the path with every character but an ASCII
///   letter or digit as "-"; past 200, cut there with "-" and a hash of the path.
/// - `~/.pi/agent/sessions/<name>`: the path with "/" and ":" as "-", in "--".
///
/// So a name can stand for several paths (/w/app/old and /w/app-old), and a
/// folder is taken for the workspace's only when nothing says otherwise.
///
/// The profile denies the parent and opens the workspace's folders in it. The
/// agents look in the pane's own folder (`Sandbox.makeAgentFolder`), which links
/// to those. A conversation begun where there's no link (a directory without one
/// yet) lands in the pane's folder, and `publish` hard links it into the real
/// one: the same file, so what the agent adds later is there too.
enum SandboxSessions {
    struct Workspace: Codable, Equatable {
        var home: String
        /// The workspace the pane can write; empty when it has none.
        var root: String
        var workingDirectory: String
        /// Of a linked worktree, the main checkout (a bare repository's own folder).
        var mainCheckout: String?
    }

    enum Agent: CaseIterable {
        case claude, pi

        /// Its folder in home, and in the pane's own folder.
        var folder: String { self == .claude ? ".claude" : ".pi/agent" }
        /// Where it keeps every project's conversations.
        var store: String { self == .claude ? ".claude/projects" : ".pi/agent/sessions" }

        /// What it names the folder for conversations begun in `directory`.
        func name(_ directory: String) -> String {
            let plain = plain(directory)
            guard self == .claude else { return "--" + plain + "--" }
            guard plain.utf8.count > 200 else { return plain }
            var hash: Int32 = 0
            for unit in directory.precomposedStringWithCanonicalMapping.utf16 { hash = hash &* 31 &+ Int32(unit) }
            return plain.prefix(200) + "-" + String(hash.magnitude, radix: 36)
        }

        /// What the name of every directory inside `directory` starts with.
        func inside(_ directory: String) -> String { (self == .claude ? "" : "--") + plain(directory) + "-" }

        private func plain(_ directory: String) -> String {
            if self == .claude {
                return String(decoding: directory.precomposedStringWithCanonicalMapping.utf16.map { unit -> UInt8 in
                    let byte = UInt8(truncatingIfNeeded: unit)
                    let kept = unit < 0x80 && (isalnum(Int32(byte)) != 0)
                    return kept ? byte : UInt8(ascii: "-")
                }, as: UTF8.self)
            }
            let path = directory.hasPrefix("/") ? String(directory.dropFirst()) : directory
            return String(path.map { "/\\:".contains($0) ? "-" : $0 })
        }
    }

    /// One agent's conversations, as a pane sees them.
    struct Store {
        /// The real folder holding every project's, with links followed.
        var parent: String
        /// The workspace's own folders in it, whether or not they exist yet.
        /// Claude Code keeps a linked worktree's memory with the main checkout, so
        /// that one folder of the main checkout's is here, not its conversations.
        var folders: [String] = []
        /// In those, conversations of a project whose path has the same name.
        var foreign: [String] = []
    }

    /// A workspace with more folders than this shows only the newest: each is a rule.
    private static let maxFolders = 300
    /// How much of Claude Code's prompt history is read, and the longest line taken
    /// from it. Far more than years of prompts come to (a few MB), so only a file
    /// that isn't really a history loses anything.
    private static let maxHistory = 64 * 1024 * 1024
    private static let maxLine = 8 * 1024 * 1024

    // MARK: - What a pane sees

    /// Only for the agents that have been used here (their folder in home exists).
    static func stores(_ w: Workspace) -> [Store] {
        Agent.allCases.filter { Sandbox.isFolder(w.home + "/" + $0.folder) }.map { agent in
            var store = Store(parent: Sandbox.realPath(w.home + "/" + agent.store))
            guard !w.root.isEmpty else { return store }  // no workspace, so no project's conversations
            let prefix = store.parent + "/"
            let rootName = agent.name(w.root), startName = agent.name(w.workingDirectory)
            let neighbours = neighbours(of: w, agent)
            // The agent itself uses the root's folder, whoever else does.
            let rootFolder = prefix + rootName
            if !isLink(rootFolder) {
                store.folders.append(Sandbox.realPath(rootFolder))
                for (file, cwd) in began(in: rootFolder) {
                    if let cwd, !Sandbox.isWithin(cwd, w.root), same(agent.name(cwd), rootName) {
                        store.foreign.append(Sandbox.realPath(rootFolder) + "/" + file)
                    }
                }
            }
            if agent == .claude, let checkout = w.mainCheckout {
                let main = prefix + agent.name(checkout), memory = main + "/memory"
                if !same(main, rootFolder), !isLink(main), !isLink(memory) { store.folders.append(Sandbox.realPath(memory)) }
            }
            if Sandbox.isWithin(w.workingDirectory, w.root), !same(startName, rootName), !exists(prefix + startName),
               couldBeInside(startName, w, agent, neighbours) {
                store.folders.append(prefix + startName)
            }
            let inside = Sandbox.folders(in: store.parent)
                .filter { path in
                    let name = (path as NSString).lastPathComponent
                    return !same(name, rootName) && couldBeInside(name, w, agent, neighbours)
                }
                .map { (path: $0, changed: modified($0)) }.sorted { $0.changed > $1.changed }
            var left = maxFolders
            for (path, _) in inside where left > 0 {
                guard let held = openFolder(path) else { continue }
                let began = began(in: held)
                guard owner(began, w) == .workspace
                        // Made for this directory, and nothing in it yet.
                        || same((path as NSString).lastPathComponent, startName) && entries(held).isEmpty else { continue }
                store.folders.append(path)
                left -= 1
                store.foreign += began.filter { $0.cwd == nil }.map { path + "/" + $0.file }
            }
            return store
        }
    }

    /// Makes the workspace's folders that aren't there yet, so that the pane's can
    /// link to them. Private, like the agents' own.
    static func makeFolders(_ w: Workspace) {
        for store in stores(w) { for folder in [store.parent] + store.folders { makeFolder(folder) } }
    }

    /// Where Claude Code keeps the rest of a conversation: the folder of its name.
    static func beside(_ transcript: String) -> String { (transcript as NSString).deletingPathExtension }

    /// The workspace's own among the prompts typed to Claude Code. The person may
    /// keep the file as a link to one elsewhere, so links are followed; but a
    /// sandboxed program could have made it, and opening a named pipe waits for a
    /// writer. So it's opened without waiting, and read only when it's a regular
    /// file. That can be of any size, with or without line breaks (a sparse one
    /// takes no disk space), so only its end is read, where the newest prompts are.
    static func prompts(_ w: Workspace) -> Data {
        guard !w.root.isEmpty,
              let held = Descriptor(open(w.home + "/.claude/history.jsonl", O_RDONLY | O_NONBLOCK | O_CLOEXEC)),
              let info = held.info, info.st_mode & S_IFMT == S_IFREG else { return Data() }
        var own = Data()
        // From the byte before, so that a line starting right there is still whole.
        lines(held, from: max(0, info.st_size - off_t(maxHistory) - 1), limit: maxHistory + 1) { line in
            if let project = string("project", in: line), Sandbox.isWithin(clean(project), w.root) {
                own.append(line)
                own.append(UInt8(ascii: "\n"))
            }
            return true
        }
        return own
    }

    // MARK: - Putting conversations in place

    /// Hard links what the pane's agents wrote in its own folder into the real
    /// ones: the folder it's named for when that is surely the workspace's, else
    /// the workspace root's. A linked worktree's memory goes with the main
    /// checkout's, as Claude Code keeps it. Never replaces anything.
    /// - Parameters:
    ///   - paneFolder: `Sandbox.makeAgentFolder`'s, which the pane can write.
    ///   - workspace: nil when it isn't known; then nothing is put in place.
    ///   - closing: the pane's program has ended. While it runs, a conversation that
    ///     doesn't yet say where it began is left for then.
    /// - Returns: whether everything is in place (what isn't stays in the pane's
    ///   folder), and which real folder each of the pane's went to.
    static func publish(_ paneFolder: String, workspace: Workspace?, closing: Bool) -> (complete: Bool, targets: [String: String]) {
        var complete = true
        var targets: [String: String] = [:]
        guard let pane = openFolder(paneFolder) else { return (true, [:]) }
        // Where nothing in the sandbox reaches: beside the pane's folder.
        var staging: (path: String, held: Descriptor)?
        defer { if let staging { rmdir(staging.path) } }
        func makeStaging() -> Descriptor? {
            if staging == nil {
                var template = Array((paneFolder + ".XXXXXX").utf8CString)
                guard mkdtemp(&template) != nil else { return nil }
                let path = String(decoding: template.dropLast().map { UInt8(bitPattern: $0) }, as: UTF8.self)
                staging = openFolder(path).map { (path, $0) }
            }
            return staging?.held
        }

        for agent in Agent.allCases {
            // The pane can put a link anywhere in its folder.
            guard let store = Descriptor(openat(pane.fd, agent.store, folderFlags | O_NOFOLLOW_ANY)) else { continue }
            let neighbours = workspace.map { Self.neighbours(of: $0, agent) } ?? []
            for name in entries(store) {
                guard let from = openFolder(name, in: store), !entries(from).isEmpty else { continue }
                guard let w = workspace else {
                    complete = false
                    continue
                }
                let parent = Sandbox.realPath(w.home + "/" + agent.store) + "/"
                // Claude Code keeps a linked worktree's memory with the main checkout's
                // conversations. Only the memory is put there (`stores`).
                var skipping: Set<String> = []
                if agent == .claude, let checkout = w.mainCheckout, same(name, agent.name(checkout)), !same(name, agent.name(w.root)),
                   let memory = openFolder("memory", in: from) {
                    let main = parent + agent.name(checkout), real = main + "/memory"
                    if !isLink(main), !isLink(real) {
                        skipping = ["memory"]
                        makeFolder(real)
                        if let staging = makeStaging(), let to = openFolder(real) {
                            if !link(memory, into: to, by: staging, closing: closing) { complete = false }
                        } else {
                            complete = false
                        }
                        if entries(from).allSatisfy(skipping.contains) { continue }
                    }
                }
                let owner = owner(began(in: from), w)
                if owner == .unknown, !closing {
                    complete = false
                    continue
                }
                let real = parent + name
                var own = owner == .workspace && couldBeInside(name, w, agent, neighbours)
                if own, exists(real) {
                    let there = openFolder(real)
                    own = there.map { entries($0).isEmpty || Self.owner(began(in: $0), w) == .workspace } ?? false
                }
                let target = own ? real : parent + agent.name(w.root.isEmpty ? w.workingDirectory : w.root)
                makeFolder(target)
                guard let staging = makeStaging(), let to = openFolder(target) else {
                    complete = false
                    continue
                }
                targets[agent.store + "/" + name] = target
                if !link(from, into: to, by: staging, closing: closing, skipping: skipping) { complete = false }
            }
        }

        // Logins, Pi's answers and Claude Code's prompts, from before the agent had
        // them in home. One that's there by now is kept. Claude Code replaces its
        // login whenever it renews it, so that waits for the last one.
        for agent in Agent.allCases where agent == .pi || closing {
            guard let w = workspace,
                  let from = Descriptor(openat(pane.fd, agent.folder, folderFlags | O_NOFOLLOW_ANY)) else { continue }
            let real = w.home + "/" + agent.folder
            for name in agent == .pi ? Sandbox.piFiles : [Sandbox.claudeLogin, "history.jsonl"] {
                // Every pane has a copy of the prompts: only typing in one makes ~/.claude.
                // Claude Code adds to it, so not another name for a file the pane can't write.
                guard let file = info(name, in: from), file.st_mode & S_IFMT == S_IFREG,
                      name != "history.jsonl" || file.st_size > 0 && file.st_nlink == 1, !exists(real + "/" + name) else { continue }
                makeFolder(real)
                guard let staging = makeStaging(), let to = openFolder(Sandbox.realPath(real)),
                      link(name, in: from, into: to, by: staging, closing: closing) else {
                    complete = false
                    continue
                }
            }
        }
        return (complete, targets)
    }

    /// Deletes the copy of ~/.claude.json in a pane's folder that stays.
    static func removeState(in paneFolder: String) {
        guard let pane = openFolder(paneFolder),
              let claude = Descriptor(openat(pane.fd, Agent.claude.folder, folderFlags | O_NOFOLLOW_ANY)) else { return }
        unlinkat(claude.fd, ".claude.json", 0)
    }

    /// Hard links everything in folder `from` into folder `to`. By descriptor and
    /// never through a link: a program in the sandbox can change either while this
    /// runs, and a link of its making mustn't bring in, or write to, a file it can't
    /// reach itself. Nor may the link get a name in `to`, where an agent outside
    /// would follow it. macOS can't link a file that's held open, so each is linked
    /// into `staging` first, which the sandbox can't change, checked there, and
    /// linked on from there.
    private static func link(_ from: Descriptor, into to: Descriptor, by staging: Descriptor, closing: Bool, skipping: Set<String> = [],
                             depth: Int = 0) -> Bool {
        guard depth <= 16 else { return false }
        var complete = true
        for name in entries(from) where !skipping.contains(name) {
            guard let here = info(name, in: from) else { continue }
            if here.st_mode & S_IFMT == S_IFDIR {
                mkdirat(to.fd, name, 0o700)
                if let source = openFolder(name, in: from), let target = openFolder(name, in: to),
                   link(source, into: target, by: staging, closing: closing, depth: depth + 1) { continue }
                complete = false
            } else if here.st_mode & S_IFMT == S_IFREG, !link(name, in: from, into: to, by: staging, closing: closing) {
                complete = false
            }
        }
        return complete
    }

    /// The same for one file. False when it's gone or swapped since, or another
    /// file has its name in `to`: neither is lost.
    static func link(_ name: String, in from: Descriptor, into to: Descriptor, by staging: Descriptor, closing: Bool) -> Bool {
        let staged = UUID().uuidString
        guard linkat(from.fd, name, staging.fd, staged, 0) == 0 else { return false }
        defer { unlinkat(staging.fd, staged, 0) }
        guard let file = info(staged, in: staging), file.st_mode & S_IFMT == S_IFREG else { return false }
        if linkat(staging.fd, staged, to.fd, name, 0) == 0 { return true }
        if errno == EXDEV { return closing && copy(staged, in: staging, to: name, in: to) }
        guard let there = info(name, in: to) else { return false }
        return there.st_ino == file.st_ino && there.st_dev == file.st_dev
    }

    /// For agents' folders on another volume than the pane's: a hard link can't
    /// cross, so the file is copied once the pane is done with it.
    static func copy(_ name: String, in folder: Descriptor, to newName: String, in target: Descriptor) -> Bool {
        guard let source = Descriptor(openat(folder.fd, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)),
              let out = Descriptor(openat(target.fd, newName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)) else { return false }
        if fcopyfile(source.fd, out.fd, nil, copyfile_flags_t(COPYFILE_DATA)) == 0 { return true }
        unlinkat(target.fd, newName, 0)
        return false
    }

    // MARK: - Whose a folder is

    private enum Owner { case unknown, workspace, other }

    /// What the transcripts in a folder say about whose it is.
    private static func owner(_ began: [(file: String, cwd: String?)], _ w: Workspace) -> Owner {
        let folders = began.compactMap(\.cwd)
        if folders.isEmpty { return .unknown }
        return !w.root.isEmpty && folders.allSatisfy { Sandbox.isWithin($0, w.root) } ? .workspace : .other
    }

    /// Whether `name` may be a directory's inside the workspace, and not that of a
    /// neighbour, or of a directory in one, whose name continues the workspace's:
    /// app-old beside app has the name of app/old.
    private static func couldBeInside(_ name: String, _ w: Workspace, _ agent: Agent, _ neighbours: [String]) -> Bool {
        guard !w.root.isEmpty, starts(name, with: agent.inside(w.root)) else { return false }
        return !neighbours.contains { same(name, agent.name($0)) || starts(name, with: agent.inside($0)) }
    }

    /// The folders beside the workspace whose names could be taken for ones in it.
    private static func neighbours(of w: Workspace, _ agent: Agent) -> [String] {
        guard !w.root.isEmpty else { return [] }
        let own = String(agent.inside(w.root).dropLast()), around = (w.root as NSString).deletingLastPathComponent
        return Sandbox.contents(of: around).keys.map { (around as NSString).appendingPathComponent($0) }.filter {
            !same($0, w.root) && starts(agent.inside($0), with: own) && Sandbox.isFolder($0)
        }
    }

    /// Two names are one folder's on a Mac's usual volume, whatever their case.
    private static func same(_ a: String, _ b: String) -> Bool { a.lowercased() == b.lowercased() }
    private static func starts(_ name: String, with prefix: String) -> Bool { name.lowercased().hasPrefix(prefix.lowercased()) }

    // MARK: - Transcripts

    private static func began(in folder: String) -> [(file: String, cwd: String?)] {
        openFolder(folder).map { began(in: $0) } ?? []
    }

    /// The transcripts in a folder, and where each began: the first `cwd` in it,
    /// which each agent writes within the first lines. Nil when it has none, and
    /// for what isn't a regular file: a link could lead anywhere, and opening a
    /// named pipe waits for a writer.
    private static func began(in folder: Descriptor) -> [(file: String, cwd: String?)] {
        entries(folder).filter { $0.hasSuffix(".jsonl") }.map { name in
            var found: String?
            if let held = Descriptor(openat(folder.fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)),
               let info = held.info, info.st_mode & S_IFMT == S_IFREG {
                var count = 0
                lines(held, from: 0, limit: 16 * 1024 * 1024) { line in
                    count += 1
                    found = string("cwd", in: line).map(clean)
                    return found == nil && count < 200
                }
            }
            return (name, found)
        }
    }

    /// The value of `key` in a line of JSON; nil when it's empty or not text.
    private static func string(_ key: String, in line: Data) -> String? {
        guard line.range(of: Data("\"\(key)\"".utf8)) != nil,
              let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let value = object[key] as? String, !value.isEmpty else { return nil }
        return value
    }

    /// Without "." and "..", and with no link followed.
    static func clean(_ path: String) -> String {
        var parts: [Substring] = []
        for part in path.split(separator: "/") where part != "." {
            if part == ".." { _ = parts.popLast() } else { parts.append(part) }
        }
        return "/" + parts.joined(separator: "/")
    }

    /// Calls `take` with each line in `limit` bytes from `start`, until it returns
    /// false. Not with a line that began before `start`, or one longer than `maxLine`.
    static func lines(_ file: Descriptor, from start: off_t, limit: Int, _ take: (Data) -> Bool) {
        var line = Data(), skipping = start > 0, at = start, left = limit
        var buffer = [UInt8](repeating: 0, count: 1 << 16)
        while left > 0 {
            let count = pread(file.fd, &buffer, min(buffer.count, left), at)
            guard count > 0 else { break }
            at += off_t(count)
            left -= count
            let goesOn = buffer.withUnsafeBytes { bytes in
                var next = 0
                while next < count, let found = memchr(bytes.baseAddress! + next, 10, count - next) {
                    let end = bytes.baseAddress!.distance(to: UnsafeRawPointer(found))
                    if !skipping {
                        line.append(contentsOf: bytes[next..<end])
                        if line.count <= maxLine, !take(line) { return false }
                    }
                    line.removeAll(keepingCapacity: true)
                    skipping = false
                    next = end + 1
                }
                if !skipping { line.append(contentsOf: bytes[next..<count]) }
                if line.count > maxLine {
                    line = Data()
                    skipping = true
                }
                return true
            }
            if !goesOn { return }
        }
        if !line.isEmpty { _ = take(line) }
    }

    // MARK: - Files

    /// An open file, closed with this.
    final class Descriptor {
        let fd: Int32
        init?(_ fd: Int32) {
            guard fd >= 0 else { return nil }
            self.fd = fd
        }
        deinit { close(fd) }

        var info: stat? {
            var info = stat()
            return fstat(fd, &info) == 0 ? info : nil
        }
    }

    static let folderFlags = O_RDONLY | O_DIRECTORY | O_CLOEXEC

    /// The folder at `path`, unless that's a link: one made by a sandboxed program
    /// would choose what the next sandbox opens.
    static func openFolder(_ path: String, in folder: Descriptor? = nil) -> Descriptor? {
        Descriptor(openat(folder?.fd ?? AT_FDCWD, path, folderFlags | O_NOFOLLOW))
    }

    static func entries(_ folder: Descriptor) -> [String] {
        let copy = dup(folder.fd)
        guard copy >= 0, let listing = fdopendir(copy) else {
            if copy >= 0 { close(copy) }
            return []
        }
        defer { closedir(listing) }
        rewinddir(listing)
        return Sandbox.names(listing).map(\.name)
    }

    static func info(_ name: String, in folder: Descriptor) -> stat? {
        var info = stat()
        return fstatat(folder.fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 ? info : nil
    }

    private static func linkInfo(_ path: String) -> stat? {
        var info = stat()
        return lstat(path, &info) == 0 ? info : nil
    }
    static func exists(_ path: String) -> Bool { linkInfo(path) != nil }
    static func isLink(_ path: String) -> Bool { linkInfo(path).map { $0.st_mode & S_IFMT == S_IFLNK } ?? false }
    private static func modified(_ path: String) -> Int { linkInfo(path)?.st_mtimespec.tv_sec ?? 0 }

    /// With the folders above it, private like the agents' own.
    static func makeFolder(_ path: String) {
        guard path != "/", !exists(path) else { return }
        makeFolder((path as NSString).deletingLastPathComponent)
        mkdir(path, 0o700)
    }
}
