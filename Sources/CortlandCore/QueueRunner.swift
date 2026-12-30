import CortlandDaemonProtocol
import Darwin
import Foundation

// The queue's runner, phase 2 (docs/queue.md in the Linux repository, "The
// runner" and "Resume"): the pure rules cortlandd's runner applies. Which item
// starts next and on what base, its branch, its worker's command and brief,
// the run's clocks (timeout and idle_timeout), resuming a gone worker in its
// own conversation, and the runner's on/off state. Ported from the Linux
// app's src/queue.{h,cpp}; nothing here touches git or a process.

/// Where an item starts from (Linux's queue::Base): every dependency merged →
/// the default branch; one unmerged → its branch; two or more → wait.
public struct QueueBase: Equatable, Sendable {
    public enum Kind: Sendable { case defaultBranch, dependency, wait }
    public var kind: Kind = .defaultBranch
    /// What to start from (empty when waiting).
    public var branch = ""
    /// The commit of `branch` it was decided on, which the worker starts
    /// from (cortlandd pins it).
    public var commit = ""
    public var waitReason = ""
    public init(kind: Kind = .defaultBranch, branch: String = "", commit: String = "", waitReason: String = "") {
        self.kind = kind
        self.branch = branch
        self.commit = commit
        self.waitReason = waitReason
    }
}

/// Pick-next's answer: the item to start (empty: none), its base, and why
/// each ready item passed over waits.
public struct QueuePick: Equatable, Sendable {
    public var id = ""
    public var base = QueueBase()
    public var waiting: [String: String] = [:]
    public init() {}
}

/// A dependency's handoff in a worker's request: what it builds on.
public struct QueueHandoff: Equatable, Sendable {
    public var id: String
    public var title: String
    public var branch: String
    public var file: String
    public var report: String
    public init(id: String, title: String, branch: String, file: String, report: String) {
        self.id = id
        self.title = title
        self.branch = branch
        self.file = file
        self.report = report
    }
}

/// One worker's idle clock (docs/queue.md, "Idle without reporting"). Its
/// turn ended without a report: the clock starts. Working again, a report, a
/// question or its exit clears it. Idle idle_timeout: nudged once a run, and
/// the clock starts over; idle that long again, the item is blocked. Kept in
/// cortlandd's memory only: a restart starts every clock over.
public struct QueueIdleClock: Equatable, Sendable {
    public var sinceMs: Int64 = 0
    public var nudged = false
    public enum Due: Sendable { case nothing, nudge, block }
    public init() {}
    public mutating func turnEnded(_ nowMs: Int64) { sinceMs = nowMs }
    public mutating func clear() { sinceMs = 0 }
    public func due(_ nowMs: Int64, limitSecs: Int) -> Due {
        if limitSecs <= 0 || sinceMs <= 0 || nowMs - sinceMs < Int64(limitSecs) * 1000 { return .nothing }
        return nudged ? .block : .nudge
    }
    public mutating func nudgedAt(_ nowMs: Int64) {
        nudged = true
        sinceMs = nowMs
    }
}

/// Whether a repository's runner is on, and why a usage limit paused it
/// (empty: it didn't). Kept in <queue folder>/runner.json.
public struct QueueRunnerState: Equatable, Sendable {
    public var on = false
    public var paused = ""
    public init(on: Bool = false, paused: String = "") {
        self.on = on
        self.paused = paused
    }
}

/// The repositories whose runner the person started, each with the cortlandd
/// (its socket) that runs it: queue-runners.json, {root: socket}. How a
/// restarted cortlandd finds them, and what makes a runner.json count: one
/// that came with a clone starts nothing, and neither does a second cortlandd.
public struct QueueRunnerStore: Sendable {
    public let path: String

    /// Empty: ~/.config/cortland/queue-runners.json, beside queue-trust.json.
    public init(path: String = "") {
        self.path = path.isEmpty
            ? (NSHomeDirectory() as NSString).appendingPathComponent(".config/cortland/queue-runners.json") : path
    }

    private func load() -> [String: String] {
        guard let data = FileManager.default.contents(atPath: path),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [:] }
        return object.compactMapValues { $0 as? String }
    }

    public func roots(daemon: String) -> [String] {
        load().filter { $0.value == daemon }.map(\.key).sorted()
    }

    public func isStarted(root: String, daemon: String) -> Bool {
        roots(daemon: daemon).contains(Queue.cleanPath(root))
    }

    public func setStarted(root: String, daemon: String, on: Bool) -> Result<Void, QueueError> {
        var all = load()
        let before = all
        let key = Queue.cleanPath(root)
        if on { all[key] = daemon } else { all.removeValue(forKey: key) }
        if all == before { return .success(()) }
        do {
            try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                    withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: all, options: [.prettyPrinted, .sortedKeys])
            try AtomicFile.replace(URL(fileURLWithPath: path), with: data, permissions: 0o600)
        } catch {
            return .failure(QueueError("couldn't write \(path): \(error.localizedDescription)"))
        }
        return .success(())
    }
}

/// The repositories with open work, for each cortlandd (its socket):
/// queue-roots.json, {socket: {root: what git and GitHub last said of its
/// accepted work}} (Queue.overviewFact). How queue_overview knows them after a
/// restart. Being in it starts nothing: that's QueueRunnerStore's.
public struct QueueRootStore: Sendable {
    public typealias Facts = [String: JSONValue]
    public let path: String

    /// Empty: ~/.config/cortland/queue-roots.json, beside queue-runners.json.
    public init(path: String = "") {
        self.path = path.isEmpty
            ? (NSHomeDirectory() as NSString).appendingPathComponent(".config/cortland/queue-roots.json") : path
    }

    private func load() -> [String: JSONValue] {
        guard let data = FileManager.default.contents(atPath: path) else { return [:] }
        return (try? JSONDecoder().decode([String: JSONValue].self, from: data)) ?? [:]
    }

    /// Each root with its facts. The first time this cortlandd asks, those
    /// whose runner it was running (`runners`).
    public func roots(daemon: String, runners: QueueRunnerStore) -> [String: Facts] {
        guard let mine = load()[daemon]?.objectValue else {
            return Dictionary(uniqueKeysWithValues: runners.roots(daemon: daemon).map { ($0, [:]) })
        }
        return mine.mapValues { $0.objectValue ?? [:] }
    }

    /// Puts `root` on the list with its facts, or takes it off (nil). Writes only a change.
    public func set(root: String, daemon: String, facts: Facts?) -> Result<Void, QueueError> {
        var all = load()
        let before = all[daemon]?.objectValue
        var mine = before ?? [:]
        mine[Queue.cleanPath(root)] = facts.map { .object($0) }
        // An empty list is written too: it says the runners were picked up.
        if mine == before { return .success(()) }
        all[daemon] = .object(mine)
        do {
            try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                    withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            try AtomicFile.replace(URL(fileURLWithPath: path), with: encoder.encode(all), permissions: 0o600)
        } catch {
            return .failure(QueueError("couldn't write \(path): \(error.localizedDescription)"))
        }
        return .success(())
    }
}

extension Queue {
    /// A time as the queue writes it ("…Z", with or without ms); nil for anything else.
    public static func time(_ s: String) -> Date? { clockTime(s) }

    // MARK: - Blocked reasons

    public static let promptReason = "waiting on a prompt"
    public static let sandboxReason = "sandbox denied"
    public static let limitReason = "usage limit"
    public static let idleReason = "idle without reporting"
    public static let apiErrorReason = "API error in pane"
    public static let loginReason = "Not logged in in pane"
    /// A sandboxed Claude worker that wasn't started, for want of a login.
    public static let loginStartReason = "Not logged in: Sandboxed Claude can't read the keychain. Log in once with "
        + "/login in a sandboxed pane; every sandboxed worker then uses that login."

    /// What a blocked item waits on, from the start of its reason: "prompt",
    /// "sandbox", "limit", "idle", "api_error", "login" or "question"; empty unless blocked.
    public static func blockedKind(_ it: QueueItem) -> String {
        guard it.state == .blocked else { return "" }
        if it.reason.hasPrefix(promptReason) { return "prompt" }
        if it.reason.lowercased().hasPrefix(sandboxReason) { return "sandbox" }
        if it.reason.hasPrefix(limitReason) { return "limit" }
        if it.reason.hasPrefix(idleReason) { return "idle" }
        if it.reason.hasPrefix(apiErrorReason) { return "api_error" }
        if it.reason.hasPrefix(loginReason) || it.reason == loginStartReason { return "login" }
        return "question"
    }

    /// The host a "sandbox denied: <host>" reason names, as Cortland writes it when
    /// the worker was stopped by one its sandbox refused ("example.com",
    /// "example.com:8443"); empty for any other reason.
    public static func deniedHost(_ it: QueueItem) -> String {
        let prefix = sandboxReason + ": "
        guard it.state == .blocked, it.reason.hasPrefix(prefix) else { return "" }
        let host = String(it.reason.dropFirst(prefix.count))
        return host.range(of: #"^(?=[^:]*\.|[^.]*:.*:)[a-z0-9.:\[\]-]+$"#, options: .regularExpression) == nil ? "" : host
    }

    /// A worker's question cut to at most `max` characters, at a word, with
    /// an ellipsis when cut.
    public static func shortReason(_ text: String, max: Int = 500) -> String {
        let t = trimmed(text)
        if t.count <= max { return t }
        var cut = String(t.prefix(max - 1))
        if let space = cut.lastIndex(where: { $0.isWhitespace }), cut.distance(from: cut.startIndex, to: space) > max / 2 {
            cut = String(cut[..<space])
        }
        return trimmed(cut) + "\u{2026}"
    }

    // MARK: - Base and pick-next

    public typealias IsMerged = (String) -> Bool
    /// The commit a branch is at now; empty when there's no such branch.
    public typealias Tip = (String) -> String

    public static func decideBase(_ it: QueueItem, lookup: Lookup, isMerged: IsMerged?, defaultBranch: String) -> QueueBase {
        if it.afterMode == .merged { return QueueBase(kind: .defaultBranch, branch: defaultBranch) }
        var unmerged: [(id: String, item: QueueItem?)] = []
        for id in it.after {
            let d = lookup(id)
            if let d, !d.branch.isEmpty, isMerged?(d.branch) == true { continue }
            unmerged.append((id, d))
        }
        if unmerged.isEmpty { return QueueBase(kind: .defaultBranch, branch: defaultBranch) }
        if unmerged.count == 1 {
            if let d = unmerged[0].item, !d.branch.isEmpty { return QueueBase(kind: .dependency, branch: d.branch) }
            return QueueBase(kind: .wait, waitReason: "\(unmerged[0].id) has no branch yet")
        }
        var ids = unmerged.map(\.id)
        if ids.count == 2 { return QueueBase(kind: .wait, waitReason: "merge \(ids[0]) or \(ids[1]) first") }
        let last = ids.removeLast()
        return QueueBase(kind: .wait, waitReason: "merge all but one of \(ids.joined(separator: ", ")) and \(last) first")
    }

    /// A ready item in merged mode with something to wait on.
    public static func waitsForMerge(_ it: QueueItem) -> Bool {
        it.state == .ready && it.afterMode == .merged && !it.after.isEmpty
    }

    /// A ready item could start now (slots aside): its dependencies are met
    /// and its base is decided. With `tip` the base is pinned to its branch's
    /// commit, and a done dependency it builds on must still be at its
    /// accepted commit.
    public static func canStart(_ it: QueueItem, lookup: Lookup, isMerged: IsMerged?, defaultBranch: String,
                                landed: ((QueueItem) -> Landing)? = nil, tip: Tip? = nil) -> (base: QueueBase?, why: String) {
        let deps = depsMet(it, lookup: lookup, landed: landed)
        if !deps.met { return (nil, deps.why) }
        var b = decideBase(it, lookup: lookup, isMerged: isMerged, defaultBranch: defaultBranch)
        if b.kind == .wait { return (nil, b.waitReason) }
        if let tip {
            b.commit = tip(b.branch)
            if b.commit.isEmpty { return (nil, "the branch \(b.branch) it would start from is gone") }
            if b.kind == .dependency {
                for id in it.after {
                    guard let d = lookup(id), d.branch == b.branch, d.state == .done, !d.acceptedCommit.isEmpty,
                          d.acceptedCommit != b.commit else { continue }
                    let accepted = String(d.acceptedCommit.prefix(7)), now = String(b.commit.prefix(7))
                    if !d.fixStarted.isEmpty {
                        return (nil, "\(id)'s branch has moved since you started a fix there (accepted \(accepted), at \(now) "
                            + "now): it waits until you accept the fix's commits with Update PR")
                    }
                    return (nil, "\(id)'s branch moved since it was accepted (accepted \(accepted), at \(now) now): move it "
                        + "back (git branch -f \(b.branch) \(d.acceptedCommit)), or put the new commits in a fix item and accept that")
                }
            }
        }
        return (b, "")
    }

    /// Whether a dependency is still the one an item was picked on.
    public static func sameRevision(_ picked: QueueItem, _ now: QueueItem) -> Bool {
        picked.id == now.id && picked.task == now.task && picked.branch == now.branch && picked.reported == now.reported
            && picked.baseCommit == now.baseCommit && (picked.acceptedCommit == now.acceptedCommit || picked.state != .done)
    }

    /// The items holding a slot: running, checking and blocked, but not a
    /// checking item whose checks wait for the heavy-check permit.
    public static func slotsHeld(_ items: [QueueItem], waitingChecks: Set<String> = []) -> Int {
        items.filter { holdsSlot($0.state) && !($0.state == .checking && waitingChecks.contains($0.id)) }.count
    }

    /// Pick-next: the first ready item in panel order whose dependencies are
    /// met and whose base can be decided, if fewer than `maxRunning` hold a slot.
    public static func pickNext(_ items: [QueueItem], maxRunning: Int, isMerged: IsMerged?, defaultBranch: String,
                                waitingChecks: Set<String> = [], landed: ((QueueItem) -> Landing)? = nil,
                                tip: Tip? = nil) -> QueuePick {
        var pick = QueuePick()
        let byId = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let lookup: Lookup = { byId[$0] }
        let busy = slotsHeld(items, waitingChecks: waitingChecks)
        let ordered = panelOrder(items)
        if busy >= maxRunning {
            for it in ordered where it.state == .ready {
                pick.waiting[it.id] = "no free slot (\(busy) running of \(maxRunning))"
            }
            return pick
        }
        for it in ordered where it.state == .ready {
            let can = canStart(it, lookup: lookup, isMerged: isMerged, defaultBranch: defaultBranch, landed: landed, tip: tip)
            guard let base = can.base else {
                pick.waiting[it.id] = can.why
                continue
            }
            pick.id = it.id
            pick.base = base
            break
        }
        return pick
    }

    /// Stale rule: the ids of items after `depId` that have started.
    public static func staleAfter(_ items: [QueueItem], _ depId: String) -> [String] {
        items.filter { $0.after.contains(depId) && started($0.state) }.map(\.id)
    }

    // MARK: - The run's files, branch and worker

    public static func reportPath(_ dir: String, _ id: String) -> String {
        (dir as NSString).appendingPathComponent("reports/\(id).md")
    }

    public static func evidenceDir(_ dir: String, _ id: String) -> String {
        (dir as NSString).appendingPathComponent("reports/\(id)")
    }

    /// Why a sandboxed run of `it` can't have the paths it allows; empty when
    /// it can. The item file may name any: never the whole home, nor `/`.
    public static func sandboxAllowError(_ it: QueueItem, home: String) -> String {
        for path in it.sandboxAllow {
            if !path.hasPrefix("/") { return "sandbox_allow: \(path) isn't an absolute path" }
            if Sandbox.opensHome(path, home: home) {
                return "sandbox_allow: \(path) would hand the sandbox your whole home: allow a folder inside it, or run it unsandboxed"
            }
        }
        return ""
    }

    /// One file in an item's evidence folder: `name` relative to the folder, `path` absolute.
    public struct EvidenceFile: Equatable, Sendable {
        public let path: String
        public let name: String
        public let kind: String
        public let size: Int

        public var json: JSONValue {
            .object(["path": .string(path), "name": .string(name), "kind": .string(kind), "size": .number(Double(size))])
        }
    }

    /// image, video, text or file, by the name's extension (case ignored).
    public static func evidenceKind(_ name: String) -> String {
        switch (name as NSString).pathExtension.lowercased() {
        case "png", "jpg", "jpeg", "gif", "webp": return "image"
        case "mp4", "webm", "mkv", "mov", "avi": return "video"
        case "txt", "md", "log", "json", "jsonl", "csv", "diff", "patch", "yaml", "yml", "toml", "xml", "svg",
             "html", "htm": return "text"
        default: return "file"
        }
    }

    /// Every regular file in the item's evidence folder and its subfolders, sorted
    /// by name (at most 10000 looked at). Links are neither followed nor listed, and
    /// a folder that is itself a link has nothing.
    public static func evidenceFiles(_ dir: String, _ id: String) -> [EvidenceFile] {
        guard isItemId(id) else { return [] }
        let folder = evidenceDir(dir, id)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard let attrs = try? fm.attributesOfItem(atPath: folder),
              attrs[.type] as? FileAttributeType != .typeSymbolicLink,
              fm.fileExists(atPath: folder, isDirectory: &isDir), isDir.boolValue,
              let walk = fm.enumerator(atPath: folder)
        else { return [] }
        var files: [EvidenceFile] = []
        while files.count < 10000, let rel = walk.nextObject() as? String {
            // fileAttributes describes the entry itself: a link is a link, never what it points to.
            guard walk.fileAttributes?[.type] as? FileAttributeType == .typeRegular else { continue }
            let size = (walk.fileAttributes?[.size] as? NSNumber)?.intValue ?? 0
            files.append(EvidenceFile(path: (folder as NSString).appendingPathComponent(rel), name: rel,
                                      kind: evidenceKind(rel), size: size))
        }
        return files.sorted { $0.name < $1.name }
    }

    /// The evidence queue_show sends: the first `max` of evidenceFiles.
    public static func evidence(_ dir: String, _ id: String, max: Int = 200) -> [EvidenceFile] {
        Array(evidenceFiles(dir, id).prefix(max))
    }

    /// The type an evidence file is given to a remote client as: a picture's
    /// own, or text/plain for any text (SVG and HTML too: never a type a
    /// browser would run). Empty for the rest, which isn't given.
    public static func evidenceMime(_ name: String) -> String {
        switch evidenceKind(name) {
        case "text": return "text/plain"
        case "image":
            let ext = (name as NSString).pathExtension.lowercased()
            return ext == "jpg" ? "image/jpeg" : "image/" + ext
        default: return ""
        }
    }

    public static let maxEvidenceBytes = 8 * 1024 * 1024

    /// Opens the evidence file `name` (relative to the item's folder) for `body`,
    /// and closes it after. What's there may change after it was listed, so each
    /// step is opened from the one before, following no link, and what was opened
    /// must be a regular file inside the folder.
    private static func withEvidence<T>(_ dir: String, _ id: String, _ name: String,
                                        _ body: (FileHandle, _ size: Int) -> Result<T, QueueError>) -> Result<T, QueueError> {
        func no(_ why: String) -> Result<T, QueueError> { .failure(QueueError(why)) }
        guard isItemId(id) else { return no("not an item id") }
        let parts = name.utf8.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false).map { String(Substring($0)) }
        if parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." || $0.utf8.contains(0) }) {
            return no("not a name in the evidence folder")
        }
        let folder = open(evidenceDir(dir, id), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else { return no("no evidence folder") }
        defer { close(folder) }
        var at = folder
        for (i, part) in parts.enumerated() where at >= 0 {
            // O_NONBLOCK: a pipe put in the file's place mustn't hang the open.
            let last = i + 1 == parts.count
            let next = openat(at, part, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | (last ? O_NONBLOCK : O_DIRECTORY))
            if at != folder { close(at) }
            at = next
        }
        guard at >= 0 else { return no("it's gone, a link or behind one, or can't be opened") }
        defer { close(at) }
        var info = stat()
        guard fstat(at, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return no("not a regular file") }
        // Where they are now: a folder on the way may have been moved out.
        func place(_ fd: Int32) -> [CChar] {
            var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            return fcntl(fd, F_GETPATH, &path) == 0 ? Array(path.prefix { $0 != 0 }) : []
        }
        let top = place(folder)
        guard !top.isEmpty, place(at).starts(with: top + [CChar(UInt8(ascii: "/"))]) else { return no("outside the evidence folder") }
        return body(FileHandle(fileDescriptor: at, closeOnDealloc: false), Int(info.st_size))
    }

    /// The bytes of the evidence file `name`, as withEvidence opens it.
    public static func readEvidence(_ dir: String, _ id: String, _ name: String) -> Result<Data, QueueError> {
        withEvidence(dir, id, name) { file, size in
            let tooBig = QueueError("it's over 8 MiB, the most that can be read here")
            if size > maxEvidenceBytes { return .failure(tooBig) }
            // It may be growing: never more than the limit.
            do {
                let data = try file.read(upToCount: maxEvidenceBytes + 1) ?? Data()
                return data.count > maxEvidenceBytes ? .failure(tooBig) : .success(data)
            } catch {
                return .failure(QueueError(error.localizedDescription))
            }
        }
    }

    /// The path of the evidence file `name`, if it's a video by its name and by
    /// its first bytes, and withEvidence opens it: the only kind given to another app.
    public static func evidenceVideo(_ dir: String, _ id: String, _ name: String) -> Result<String, QueueError> {
        guard evidenceKind(name) == "video" else { return .failure(QueueError("not a video's name")) }
        return withEvidence(dir, id, name) { file, _ in
            do {
                guard isVideo(try file.read(upToCount: 12) ?? Data()) else { return .failure(QueueError("its content isn't a video")) }
                return .success((evidenceDir(dir, id) as NSString).appendingPathComponent(name))
            } catch {
                return .failure(QueueError(error.localizedDescription))
            }
        }
    }

    /// Whether a file's first 12 bytes are an MP4's or MOV's, a WebM's or MKV's, or an AVI's.
    private static func isVideo(_ head: Data) -> Bool {
        if head.starts(with: [0x1A, 0x45, 0xDF, 0xA3]) { return true }
        if head.starts(with: Data("RIFF".utf8)) { return head.dropFirst(8) == Data("AVI ".utf8) }
        return ["ftyp", "moov", "mdat", "wide", "free", "skip"].contains { head.dropFirst(4).starts(with: Data($0.utf8)) }
    }

    /// "Sort results by updated_at!" → "sort-results-by-updated-at", at most
    /// 40 characters, "item" when nothing is left.
    public static func slug(_ title: String) -> String {
        var out = ""
        var dash = false
        for c in title.lowercased() {
            if (c >= "a" && c <= "z") || (c >= "0" && c <= "9") {
                if dash && !out.isEmpty { out.append("-") }
                out.append(c)
                dash = false
            } else {
                dash = true
            }
            if out.count >= 40 { break }
        }
        while out.hasSuffix("-") { out.removeLast() }
        return out.isEmpty ? "item" : out
    }

    /// The branch a run works on: queue/<id>-<slug>, with "-2", "-3", … when
    /// `taken` says an earlier run's branch is still there.
    public static func branchFor(_ it: QueueItem, taken: ((String) -> Bool)? = nil) -> String {
        let base = "queue/\(it.id)-\(slug(it.title))"
        guard let taken, taken(base) else { return base }
        for n in 2..<1000 where !taken("\(base)-\(n)") { return "\(base)-\(n)" }
        return base
    }

    /// A command line as argv, as Qt's QProcess::splitCommand reads it:
    /// whitespace separates, double quotes group, and "" inside quotes is one
    /// literal quote.
    public static func splitCommand(_ command: String) -> [String] {
        var args: [String] = []
        var tmp = ""
        var quoteCount = 0
        var inQuote = false
        var any = false
        for c in command {
            if c == "\"" {
                quoteCount += 1
                any = true
                if quoteCount == 3 {
                    quoteCount = 0
                    tmp.append(c)
                }
                continue
            }
            if quoteCount > 0 {
                if quoteCount == 1 { inQuote.toggle() }
                quoteCount = 0
            }
            if !inQuote && c.isWhitespace {
                if !tmp.isEmpty || any { args.append(tmp) }
                tmp = ""
                any = false
            } else {
                tmp.append(c)
                any = true
            }
        }
        if !tmp.isEmpty || any { args.append(tmp) }
        return args
    }

    /// The worker command as argv: the item's, else `fallback`.
    public static func workerArgv(_ it: QueueItem, fallback: String) -> [String] {
        let cmd = trimmed(it.worker).isEmpty ? trimmed(fallback) : trimmed(it.worker)
        return splitCommand(cmd)
    }

    /// The task a run becomes: the spec verbatim, then a handoff note per dependency.
    public static func taskRequest(_ it: QueueItem, deps: [QueueHandoff]) -> String {
        var out = "Queue item \(it.id): \(it.title.isEmpty ? it.id : it.title)\n\n"
        out += trimmed(it.body) + "\n"
        if !deps.isEmpty {
            out += "\n## Handoff\n\nThis item builds on the work below. Read each one's spec and report first, so you know "
                + "what already exists; don't redo or change it here (if it has a bug that blocks you, ask).\n"
            for d in deps {
                out += "\n### \(d.id): \(d.title.isEmpty ? d.id : d.title)\n"
                if !d.branch.isEmpty { out += "Branch: \(d.branch)\n" }
                if !d.file.isEmpty { out += "Spec: \(d.file)\n" }
                var report = trimmed(d.report)
                if report.count > 4000 { report = String(report.prefix(4000)) + "\n[… cut]" }
                out += report.isEmpty ? "Report: none\n" : "Report:\n\(report)\n"
            }
        }
        return out
    }

    /// How a worker's part starts: the item, its branch, its base and what it
    /// merges in. Its task keeps it, so a resume can tell they're unchanged.
    static func workerRun(_ it: QueueItem) -> String {
        var part = "Do queue item \(it.id), as the request above describes, in this worktree"
        if !it.branch.isEmpty { part += " (branch \(it.branch)" }
        if !it.base.isEmpty { part += ", started from \(it.base)" }
        if !it.branch.isEmpty { part += ")" }
        part += ". Commit your work on this branch; "
        part += it.mergeTarget.isEmpty
            ? "never merge, rebase or push"
            : "merge \(it.mergeTarget) into it as the request says, and never merge anything else, rebase or push"
        return part
    }

    public static func workerPart(_ it: QueueItem, evidence: String = "") -> String {
        var part = workerRun(it)
        part += ". Cortland runs the checks when you report, and a person reviews the result. A report with "
            + "uncommitted changes (new files included) comes back to you: commit first.\n"
            + "Commits are the person's: Cortland gives git their name and email. If git doesn't know who you are, ask "
            + "(cortland-ctl ask); never set an identity yourself (no git config user.*, --author or -c user.*).\n"
            + "A bug outside your item that blocks you: ask. One that doesn't: first compare it with the original task's "
            + "goal. If this branch or stack broke something that worked, or misses what its spec asks for, add a fix "
            + "item for the person, cortland-ctl queue add --fix-of <id of the item whose work has the bug> --test "
            + "<each failing test> \"<what's wrong, where, how to tell it's fixed>\", say so in your report, and carry on. "
            + "It's compared with the queue and the default branch first: if it isn't added because it may be known, "
            + "compare the failing tests and causes, not titles: the same failure and cause already in the queue, add "
            + "nothing and report that item; fixed on the default branch but not here, report that it needs bringing in; "
            + "your own fix is on the branch and the test still fails, or it's another problem in the same test or file, "
            + "add it with --distinct \"<why, naming each item>\"; part of it known, add the rest alone; can't tell, add "
            + "it with --uncertain \"<what you saw>\". Related fixes small enough to review in one sitting are one item. "
            + "Write it in plain English, with no labels or code phrases. If it's an edge case that was there before, or "
            + "a cleanup beside the goal, don't add a fix item: note it briefly in your report. Never leave a finding out "
            + "of your report.\n"
            + "If the sandbox denies something you need (a read-only file system, permission denied, no network, a "
            + "missing path), don't work around it: ask with cortland-ctl ask \"sandbox denied: <the path or command, "
            + "and why you need it>\". Answers arrive in your input; a correction from the person overruling the lead "
            + "replaces the lead's answer. If you're told to stop because your base changed, stop and commit nothing "
            + "more.\n"
            + "Long or background commands: run them under timeout (timeout 10m <command>). Give any wait loop a "
            + "deadline, and make it print why it stopped. Before you report, stop every background process you "
            + "started. Don't end your turn to wait on something you can't see making progress: a turn that ends without "
            + "a report gets one reminder, then the item goes to the person.\n"
            + "Report what changed and what the person should know, such as a \"done when\" point not met or anything "
            + "done differently. What you ran or looked at goes in a list, not in the text too: add --claims - to "
            + "cortland-ctl report, with JSON on stdin, \(claimsForm)."
        if !it.fixOf.isEmpty {
            part += "\nThis item is itself a fix of \(it.fixOf). Read the original task with cortland-ctl queue show "
                + "\(it.fixOf) (its \"spec\"; if it has a \"fix_of\" too, follow that back to the first item)."
        }
        if !evidence.isEmpty {
            part += "\nEvidence: save screenshots, recordings and other evidence of your work in \(evidence) (a "
                + "scratch folder is gone by review) and cite each in your list, or by that path in your report. A change "
                + "to the interface needs a screenshot."
        }
        return part
    }

    public static func workerDoneWhen(_ it: QueueItem) -> String {
        let dw = trimmed(it.doneWhen)
        if dw.isEmpty || dw.lowercased() == "verify" {
            return "The repository's checks pass (cortland-ctl verify --wait) and your work is committed."
        }
        return dw
    }

    // MARK: - Clocks

    /// "2h", "90m", "1h30m", "45s" → seconds; nil for anything else.
    public static func durationSeconds(_ text: String) -> Int? {
        let t = trimmed(text).lowercased().replacingOccurrences(of: " ", with: "")
        guard !t.isEmpty, let m = try? NSRegularExpression(pattern: #"^(?:(\d+)h)?(?:(\d+)m(?:in)?)?(?:(\d+)s)?$"#)
            .firstMatch(in: t, range: NSRange(t.startIndex..., in: t)), m.range.length > 0 else { return nil }
        func part(_ i: Int) -> Int {
            guard let r = Range(m.range(at: i), in: t) else { return 0 }
            return Int(t[r]) ?? 0
        }
        let secs = part(1) * 3600 + part(2) * 60 + part(3)
        return secs > 0 ? secs : nil
    }

    /// The limit a run has ("3h"): the item's own timeout, else `defaultTimeout`;
    /// empty when there's none.
    public static func timeoutLimit(_ it: QueueItem, defaultTimeout: String) -> String {
        let timeout = trimmed(trimmed(it.timeout).isEmpty ? defaultTimeout : it.timeout)
        return durationSeconds(timeout) != nil ? timeout : ""
    }

    /// Why a running item must stop now: past its timeout in this run's
    /// running time (not checks, review or blocked, nor its worker's wait for
    /// its turn to run checks: skipCheckWait). Empty when it may go on.
    public static func timeoutReason(_ it: QueueItem, now: Date, defaultTimeout: String) -> String {
        guard it.state == .running else { return "" }
        let timeout = timeoutLimit(it, defaultTimeout: defaultTimeout)
        guard !timeout.isEmpty, let limit = durationSeconds(timeout) else { return "" }
        if it.runningSince.isEmpty && it.ranSecs == 0 && clockTime(it.started) == nil { return "" }
        if runSeconds(it, now: now) < limit { return "" }
        return "timed out after \(timeout): the worker was stopped"
    }

    /// budget_usd in dollars ("10", "7.50", "$7.50"); nil when it's unset or
    /// isn't a number above 0.
    public static func budgetUsd(_ it: QueueItem) -> Double? {
        var t = trimmed(it.budgetUsd)
        if t.hasPrefix("$") { t = trimmed(String(t.dropFirst())) }
        // Double reads "0x10" and "inf" too.
        guard t.allSatisfy({ "0123456789.".contains($0) }), let v = Double(t), v > 0 else { return nil }
        return v
    }

    /// Why a running or blocked item must stop now: its worker's estimated
    /// cost is at or over budget_usd. Empty when it may go on.
    public static func overBudgetReason(_ it: QueueItem, costUsd: Double) -> String {
        guard it.state == .running || it.state == .blocked, let budget = budgetUsd(it), costUsd >= budget else { return "" }
        return String(format: "over budget: $%.2f of $%.2f: the worker was stopped", costUsd, budget)
    }

    /// A new run of an item that stays running (its gone worker resumed by
    /// itself): the clock back at 0 from `now`, and no longer timed out.
    public static func restartRun(_ it: inout QueueItem, now: Date = Date()) {
        it.ranSecs = 0
        it.runningSince = it.state == .running ? clockText(now) : ""
        it.timedOut = ""
    }

    /// [queue] idle_timeout in seconds; 0 when it's off ("0", "off", "none",
    /// "false"). Anything else that isn't a duration means 15m.
    public static func idleTimeoutSeconds(_ text: String) -> Int {
        let t = trimmed(text).lowercased()
        if ["0", "off", "none", "false"].contains(t) { return 0 }
        return durationSeconds(t) ?? 15 * 60
    }

    /// "15m", "1h 5m", "40s".
    public static func spanText(_ secs: Int) -> String {
        let s = max(0, secs)
        let h = s / 3600, m = s % 3600 / 60
        if h > 0 { return m > 0 ? "\(h)h \(m)m" : "\(h)h" }
        if m > 0 { return "\(m)m" }
        return "\(s % 60)s"
    }

    public static func idleNudgeText(_ idleSecs: Int) -> String {
        "Your turn ended \(spanText(idleSecs)) ago without a report. If you're waiting on something (a background "
            + "command, a build), check that it's still making progress, and stop anything stuck or looping. Then report "
            + "with cortland-ctl report, or ask with cortland-ctl ask."
    }

    public static func idleBlockedReason(_ shortPane: String) -> String { "\(idleReason) in pane \(shortPane)" }

    /// The line on a worker's screen saying it hit a usage or rate limit;
    /// empty when there's none.
    public static func rateLimitLine(_ screen: String) -> String {
        lastMatchingLine(screen, #"(usage limit|hit your (usage )?limit|(5-hour|weekly|session|daily) limit|limit reached|rate[ _-]?limit(ed)?\b|too many requests|api error: 429|overloaded_error)"#)
    }

    /// The line on a sandboxed worker's screen saying the sandbox refused it
    /// something (Linux's wording, and Seatbelt's own), or `nestedSandboxReason`;
    /// empty when there's none.
    public static func sandboxDenialLine(_ screen: String) -> String {
        if !lastMatchingLine(screen, nestedSandboxDenial).isEmpty { return nestedSandboxReason }
        return lastMatchingLine(screen, #"(read-only file system|operation not permitted|permission denied|EROFS|EACCES|EPERM|^sandbox-exec: |\bdeny\(1\))"#)
    }

    /// Why a tool that starts its own sandbox (SwiftPM, for one) fails in a sandboxed pane.
    public static let nestedSandboxReason = "A tool tried to start its own sandbox (sandbox-exec), which macOS can't "
        + "start inside Cortland's. Turn that tool's sandbox off, or run this item unsandboxed."

    private static let nestedSandboxDenial = "sandbox_apply: Operation not permitted"

    /// Whether output says a tool's own sandbox-exec was refused, looked for
    /// as it's read: only its end is kept.
    public struct NestedSandboxScan: Sendable {
        public private(set) var found = false
        /// The end of what was read, where a denial may have begun.
        private var end = Data()
        private static let denial = Data(nestedSandboxDenial.utf8)

        public init() {}

        public mutating func read(_ bytes: ArraySlice<UInt8>) {
            guard !found else { return }
            end.append(contentsOf: bytes)
            found = end.range(of: Self.denial) != nil
            end = Data(end.suffix(Self.denial.count - 1))
        }
    }

    /// The line on a worker's screen saying the network failed, however its agent
    /// or a tool puts it (Claude Code, Codex, Pi, curl, npm, git, Python); empty when
    /// there's none, or when a server answered (an "API Error: 529 …").
    public static func networkErrorLine(_ screen: String) -> String {
        lastMatchingLine(screen, #"(API Error:(?!\s*\d{3}\b)|(unable|failed|couldn.?t|could not|can.?t|cannot) (to )?(connect|reach|resolve)|"#
            + #"connect(ion)? (tunnel )?(error|failed|refused|reset|closed|timed out)|network (error|is unreachable)|"#
            + #"fetch failed|error sending request|stream disconnected|tunnel(l?ing)? (failed|socket|connection)|"#
            + #"proxy (error|response|responded|connect)|ECONN(REFUSED|RESET|ABORTED)|ENOTFOUND|EAI_AGAIN|ETIMEDOUT|"#
            + #"\b403\b|forbidden|list of allowed hosts)"#)
    }

    /// The last line of `screen` matching `pattern`. A narrow pane wraps a
    /// message across rows, so the rows are also read run together, and the
    /// text around the last match is returned.
    private static func lastMatchingLine(_ screen: String, _ pattern: String) -> String {
        guard let re = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return "" }
        func matches(_ s: String) -> Bool { re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil }
        let lines = screen.components(separatedBy: "\n")
        for line in lines.reversed() {
            let l = simplified(line)
            if !l.isEmpty && matches(l) { return String(l.prefix(300)) }
        }
        let joined = lines.map { trimmed($0) }.joined()
        let ns = joined as NSString
        guard let last = re.matches(in: joined, range: NSRange(location: 0, length: ns.length)).last else { return "" }
        let from = max(0, last.range.location - 120)
        return String(simplified(ns.substring(with: NSRange(location: from, length: last.range.location + last.range.length - from)))
            .prefix(300))
    }

    /// The line on a worker's screen where its CLI says its turn ended on an
    /// API error ("API Error: Can't reach the API server…"), with the line
    /// after it when the message wraps; empty when there's none.
    public static func apiErrorLine(_ screen: String) -> String {
        let lines = screen.components(separatedBy: "\n")
        guard let i = lines.lastIndex(where: { $0.range(of: #"^\W*API Error:"#, options: [.regularExpression, .caseInsensitive]) != nil })
        else { return "" }
        var text = simplified(lines[i].replacingOccurrences(of: #"^[^A-Za-z]+"#, with: "", options: .regularExpression))
        if i + 1 < lines.count {
            let next = simplified(lines[i + 1])
            if next.hasPrefix("(") || (!next.isEmpty && next.first?.isLowercase == true) { text += " " + next }
        }
        return String(text.prefix(300))
    }

    /// The line on a worker's screen where its CLI says it isn't logged in;
    /// empty when there's none. It starts its row, after the CLI's own marks:
    /// the same words quoted in code or a diff don't count. A narrow pane
    /// wraps it, so the rows after are read with it, spaces aside.
    public static func loginLine(_ screen: String) -> String {
        // Claude Code's, then Codex's and agy's, as their binaries have them.
        let pattern = #"^((notloggedin|loginexpired|loginreacheditstimelimit|oauthtokenrevoked)[·∙•](please)?run/login"#
            + #"|pleaserun/login[·∙•]|(session|yoursessionhas)expired\.pleaserun/logintosigninagain"#
            + #"|notloggedin\.run`codexlogin`|your(accesstoken|authenticationsession)couldnotberefreshed"#
            + #"|notsignedin;run.{1,40}login.?tosignin"#
            + #"|(error:)?authenticationrequired\.run.{1,40}tologin)"#
        let lines = screen.components(separatedBy: "\n")
        for i in lines.indices.reversed() {
            let rows = lines[i..<min(i + 8, lines.count)]
            func bare(_ s: String) -> String {
                String(s.filter { !$0.isWhitespace }).replacingOccurrences(
                    of: #"^[^\p{L}\p{N}"'`+\-]+"#, with: "", options: .regularExpression)
            }
            // A blank row starts nothing: the next one does.
            if bare(lines[i]).isEmpty { continue }
            func says(_ text: String, _ pattern: String) -> Bool {
                text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
            }
            // Either of Claude's on its own is the whole line: no words go on below.
            let alone = rows.indices.contains { end in
                let after = end + 1 < lines.count ? trimmed(lines[end + 1]) : ""
                return says(bare(lines[i...end].joined()), #"^(notloggedin|pleaserun/login)\.?$"#)
                    && after.first.map { !$0.isLetter && !$0.isNumber } != false
            }
            if alone || says(bare(rows.joined()), pattern) {
                let text = rows.prefix { !trimmed($0).isEmpty }.map { trimmed($0) }.joined(separator: " ")
                return String(simplified(text).prefix(300))
            }
        }
        return ""
    }

    /// The reason for a worker whose turn ended not logged in.
    public static func loginBlockedReason(_ shortPane: String, claude: Bool) -> String {
        "\(loginReason) \(shortPane): \(claude ? "run /login" : "log in") there, then send it a message"
    }

    public static func isClaude(_ argv: [String]) -> Bool {
        ((argv.first ?? "") as NSString).lastPathComponent == "claude"
    }

    /// Whether a sandboxed Claude, which can't read the keychain, has a way
    /// to log in: a login saved in its credentials file, or a key that isn't
    /// empty in `environment` (what reaches the sandbox) or its settings.
    /// A provider switch (Bedrock, Vertex) is no credential.
    public static func sandboxedClaudeHasLogin(home: String, environment: [String]) -> Bool {
        let keys = ["ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "CLAUDE_CODE_OAUTH_TOKEN"]
        func filled(_ value: Any?) -> Bool { !trimmed(value as? String ?? "").isEmpty }
        let set = environment.compactMap { entry -> (String, String)? in
            guard let eq = entry.firstIndex(of: "=") else { return nil }
            return (String(entry[..<eq]), String(entry[entry.index(after: eq)...]))
        }
        if set.contains(where: { keys.contains($0.0) && filled($0.1) }) { return true }
        let own = set.last { $0.0 == "CLAUDE_CONFIG_DIR" }?.1 ?? ""
        let folder = own.isEmpty ? home + "/.claude" : own
        if let data = FileManager.default.contents(atPath: folder + "/.credentials.json"),
           hasTopLevelKey("claudeAiOauth", in: data) { return true }
        guard let data = FileManager.default.contents(atPath: folder + "/settings.json"),
              let settings = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return false }
        if filled(settings["apiKeyHelper"]) { return true }
        let env = settings["env"] as? [String: Any]
        return keys.contains { filled(env?[$0]) }
    }

    /// Whether the JSON object in `data` has `key` itself (not nested). No
    /// value is decoded: a credentials file's tokens never become strings.
    private static func hasTopLevelKey(_ key: String, in data: Data) -> Bool {
        let bytes = [UInt8](data), wanted = [UInt8](key.utf8)
        let space: Set<UInt8> = [0x20, 0x09, 0x0A, 0x0D]
        var depth = 0, i = 0
        guard bytes.first(where: { !space.contains($0) }) == UInt8(ascii: "{") else { return false }
        while i < bytes.count {
            switch bytes[i] {
            case UInt8(ascii: "{"), UInt8(ascii: "["): depth += 1
            case UInt8(ascii: "}"), UInt8(ascii: "]"): depth -= 1
            case UInt8(ascii: "\""):
                let start = i + 1
                i = start
                while i < bytes.count && bytes[i] != UInt8(ascii: "\"") { i += bytes[i] == UInt8(ascii: "\\") ? 2 : 1 }
                guard i < bytes.count else { return false }
                // A key is the string a colon follows.
                if depth == 1 && bytes[start..<i].elementsEqual(wanted)
                    && bytes[(i + 1)...].first(where: { !space.contains($0) }) == UInt8(ascii: ":") { return true }
            default: break
            }
            i += 1
        }
        return false
    }

    // MARK: - Resume

    private static func okConversationId(_ id: String) -> Bool {
        id.range(of: "^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$", options: .regularExpression) != nil
    }

    /// The conversation a pane was launched into, from its argv: "claude:<id>"
    /// for `claude --resume <id>` (-r, --resume=<id>, --session-id <id>),
    /// "codex:<id>" for `codex resume <id>`, "agy:<id>" for `agy
    /// --conversation <id>`. Empty for anything else.
    public static func launchConversation(_ argv: [String]) -> String {
        guard let first = argv.first else { return "" }
        let prog = (first as NSString).lastPathComponent
        func flagValue(_ flags: [String]) -> String? {
            var found = ""
            var i = 1
            while i < argv.count {
                let a = argv[i]
                if a == "--" { break }
                var v = ""
                for f in flags {
                    if a == f && i + 1 < argv.count { v = argv[i + 1] } else if f.hasPrefix("--") && a.hasPrefix(f + "=") {
                        v = String(a.dropFirst(f.count + 1))
                    }
                }
                i += 1
                if v.isEmpty { continue }
                if !okConversationId(v) || (!found.isEmpty && found != v) { return nil }
                found = v
            }
            return found
        }
        switch prog {
        case "claude":
            let id = flagValue(["--resume", "-r", "--session-id"]) ?? ""
            if argv.contains("--fork-session") { return "" }
            return id.isEmpty ? "" : "claude:" + id
        case "agy":
            let id = flagValue(["--conversation"]) ?? ""
            return id.isEmpty ? "" : "agy:" + id
        case "codex":
            var i = 1
            while i + 1 < argv.count {
                if argv[i] == "--" { break }
                if argv[i] != "resume" {
                    i += 1
                    continue
                }
                for j in (i + 1)..<argv.count where !argv[j].hasPrefix("-") {
                    return okConversationId(argv[j]) ? "codex:" + argv[j] : ""
                }
                return ""
            }
            return ""
        default:
            return ""
        }
    }

    /// The argv that resumes a gone worker in `conversation`, typing `prompt`
    /// to it first: the worker's own command (its model, its flags) when it
    /// runs that agent, without a conversation it named, else the bare
    /// agent; then `--resume <id>` (claude), `resume <id>` (codex) or
    /// `--conversation <id>` (agy). Empty for anything else.
    public static func resumeArgv(_ workerArgv: [String], conversation: String, prompt: String) -> [String] {
        guard let colon = conversation.firstIndex(of: ":"), colon != conversation.startIndex else { return [] }
        let agent = String(conversation[..<colon]), id = String(conversation[conversation.index(after: colon)...])
        guard okConversationId(id), ["claude", "codex", "agy"].contains(agent) else { return [] }
        var argv: [String] = []
        if let first = workerArgv.first, (first as NSString).lastPathComponent == agent {
            argv.append(first)
            var i = 1
            while i < workerArgv.count {
                let a = workerArgv[i]
                i += 1
                if agent == "claude" {
                    if a == "--resume" || a == "-r" || a == "--session-id" {
                        i += 1
                        continue
                    }
                    if a.hasPrefix("--resume=") || a.hasPrefix("--session-id=") || a == "--fork-session"
                        || a == "--continue" || a == "-c" { continue }
                } else if agent == "agy" {
                    if a == "--conversation" {
                        i += 1
                        continue
                    }
                    if a.hasPrefix("--conversation=") { continue }
                } else if a == "resume" {
                    break
                }
                argv.append(a)
            }
        } else {
            argv.append(agent)
        }
        switch agent {
        case "claude": argv += ["--resume", id]
        case "codex": argv += ["resume", id]
        default: argv += ["--conversation", id]
        }
        if !prompt.isEmpty { argv.append(prompt) }
        return argv
    }

    public static func resumePrompt(_ it: QueueItem) -> String {
        if !it.timedOut.isEmpty {
            return "You were stopped at the queue's time limit (\(it.timedOut) for a run), and the person resumed you. "
                + "Your worktree and conversation are as you left them: carry on where you left off: queue item \(it.id), "
                + "\"\(it.title)\". Report with cortland-ctl report when done."
        }
        return "Cortland restarted and your session ended. Carry on where you left off: queue item \(it.id), "
            + "\"\(it.title)\". Report with cortland-ctl report when done."
    }

    public static func autoResumePrompt(_ it: QueueItem, why: String) -> String {
        "Your session ended before you reported (\(why)), and Cortland resumed it. Carry on where you left off: queue "
            + "item \(it.id), \"\(it.title)\". Report with cortland-ctl report when done."
    }

    public static func goneReason(_ why: String, autoResumes: Int) -> String {
        guard autoResumes > 0 else { return why }
        return "\(why); resumed \(autoResumes) \(autoResumes == 1 ? "time" : "times") already"
    }

    /// The agent is reviewing it (phase 3): no verdict yet, a reviewer started or pending.
    public static func reviewing(_ it: QueueItem) -> Bool {
        it.state == .review && it.verdict.isEmpty && (!it.reviewStarted.isEmpty || !it.reviewPending.isEmpty)
    }

    /// Why `it`'s gone worker can't be resumed, as far as the item says;
    /// empty when it can. Whether its session is gone, and its task, are
    /// cortlandd's to check.
    public static func resumeBlocker(_ it: QueueItem, worktreeExists: Bool) -> String {
        if it.state != .review && it.state != .blocked {
            return "\(it.id) is \(it.state.rawValue): resume is for an item in review or blocked"
        }
        if reviewing(it) {
            return "The agent is still reviewing \(it.id): wait for its verdict, or stop the reviewer first"
        }
        if it.task.isEmpty || it.workerId.isEmpty || it.branch.isEmpty {
            return "\(it.id) has no run to resume: retry it instead"
        }
        if it.workerConversation.isEmpty {
            return "Cortland doesn't know \(it.id)'s worker's conversation, so it can't resume it: retry it instead"
        }
        if resumeArgv([], conversation: it.workerConversation, prompt: "").isEmpty {
            return "\(it.id)'s worker's conversation (\(it.workerConversation)) isn't one Cortland can resume: retry it instead"
        }
        if it.worktree.isEmpty || !worktreeExists {
            return "\(it.id)'s worktree is gone, so its worker can't carry on there: retry it instead"
        }
        return ""
    }

    /// Why the run `it` names isn't the one the queue started for it in
    /// `root`, by that run's task; empty when it is. The item file may have
    /// been edited since. Its worktree is cortlandd's to check.
    public static func resumeMismatch(_ it: QueueItem, task: TaskBoard.Task, root: String) -> String {
        func changed(_ fields: String) -> String {
            "\(it.id)'s \(fields) in the item file isn't what its run was started with, so its worker can't be resumed: "
                + "retry it instead"
        }
        guard task.queueRoot == root, task.queueItem == it.id,
              let worker = task.workers.first(where: { $0.id == it.workerId && $0.role == it.id }) else {
            return changed("task or worker")
        }
        guard worker.part.hasPrefix(workerRun(it)) else { return changed("branch, base or merge_target") }
        guard !worker.conversation.isEmpty, worker.conversation == it.workerConversation else {
            return changed("worker's conversation")
        }
        return ""
    }

    /// The conversation an agent's transcript belongs to: "claude:<uuid>" for
    /// ~/.claude/projects/<dir>/<uuid>.jsonl, "codex:<uuid>" for a Codex
    /// rollout-…-<uuid>.jsonl; empty otherwise.
    public static func transcriptConversation(_ path: String) -> String {
        let name = (path as NSString).lastPathComponent
        let pattern = "([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})\\.jsonl$"
        guard let r = name.range(of: pattern, options: .regularExpression) else { return "" }
        let id = String(name[r].dropLast(6)).lowercased()
        if path.contains("/.claude/projects/") && name.count == id.count + 6 { return "claude:" + id }
        if path.contains("/.codex/sessions/") && name.hasPrefix("rollout-") { return "codex:" + id }
        return ""
    }

    // MARK: - The runner's state

    public static func runnerPath(_ dir: String) -> String { (dir as NSString).appendingPathComponent("runner.json") }

    /// Off when there's no file, or it can't be read; never on while paused.
    public static func loadRunner(_ dir: String) -> QueueRunnerState {
        guard let data = FileManager.default.contents(atPath: runnerPath(dir)), data.count <= 64 * 1024,
              let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return QueueRunnerState() }
        let paused = o["paused"] as? String ?? ""
        return QueueRunnerState(on: (o["on"] as? Bool ?? false) && paused.isEmpty, paused: paused)
    }

    /// Writes only a change: the folder is watched.
    public static func saveRunner(_ dir: String, _ state: QueueRunnerState) -> Result<Void, QueueError> {
        if loadRunner(dir) == state { return .success(()) }
        var o: [String: Any] = ["on": state.on]
        if !state.paused.isEmpty { o["paused"] = state.paused }
        guard let data = try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return .failure(QueueError("couldn't encode runner.json")) }
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return save(runnerPath(dir), text + "\n")
    }
}
