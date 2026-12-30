import Darwin
import CortlandDaemonProtocol
import CortlandProof
import Foundation

/// Tasks: a lead agent's job, split among workers in panes. Each task has an
/// id (`tk3f9`), each worker an id under it (`tk3f9.2`), and the task keeps a
/// file, <repo>/.cortland/tasks/<id>.md, holding the person's request word for
/// word, every worker's part, the decisions made, and every message between
/// the lead and its workers. Cortland writes the file; agents read it.
public enum TaskBoard {
    public struct Worker: Equatable, Sendable {
        /// "tk3f9.2"
        public let id: String
        public var paneID: UUID?
        /// "reviewer"
        public var role: String
        /// What it's responsible for.
        public var part: String
        public var doneWhen: String
        /// What it runs, for the record.
        public var command: String
        /// starting, working, waiting on lead, reported, accepted, exited N,
        /// ended, closed, accepted, closed
        public var status: String
        /// Proof (CortlandProof's Proof): what `cortland-ctl proof` sent
        /// (Proof.toJSON), empty for none. `proofAsked`: Cortland has asked it
        /// once. `changed`: the files it changed, once looked at after it
        /// reported or sent proof (nil until then).
        public var proof: JSONObject = [:]
        public var proofAsked = false
        public var changed: [String]?
        /// A queue worker's conversation ("claude:<id>"), as its session had
        /// it: what a resume of it must match. Empty until known.
        public var conversation = ""
        /// Whether a queue worker started in a sandbox: a resume of it does
        /// too. Nil for one from before this was kept.
        public var sandboxed: Bool?

        public init(
            id: String,
            paneID: UUID?,
            role: String,
            part: String,
            doneWhen: String,
            command: String,
            status: String,
            proof: JSONObject = [:],
            proofAsked: Bool = false,
            changed: [String]? = nil
        ) {
            self.id = id
            self.paneID = paneID
            self.role = role
            self.part = part
            self.doneWhen = doneWhen
            self.command = command
            self.status = status
            self.proof = proof
            self.proofAsked = proofAsked
            self.changed = changed
        }

        /// How a worker is shown in envelopes and the log: "tk3f9.2 reviewer".
        public var label: String { role.isEmpty ? id : "\(id) \(role)" }
    }

    public struct Entry: Equatable, Sendable {
        public let at: Date
        /// "lead", "tk3f9.2 reviewer", "you"
        public let from: String
        public let to: String
        /// message, question, report, note, exit, accepted, done
        public let kind: String
        public let text: String

        public init(at: Date, from: String, to: String, kind: String, text: String) {
            self.at = at
            self.from = from
            self.to = to
            self.kind = kind
            self.text = text
        }
    }

    public struct Task: Equatable, Sendable {
        public let id: String
        public var title: String
        /// Verbatim.
        public let request: String
        public let leadPane: UUID
        public var file: String
        public let created: Date
        public var workers: [Worker]
        public var log: [Entry]
        public var summary: String
        public var done: Bool
        public var nextWorker: Int
        /// The queue item it runs, for the queue's tasks (section 7); "" for
        /// the rest. The queue's workers and reviewers get no proof cards.
        public var queueItem = ""
        /// The queue's own tasks are led by Cortland, not a pane: the main
        /// checkout whose queue runs it, and `leadPane` is `queueLead` (no
        /// pane). Task files write the lead as "queue:<root>", as on Linux.
        public var queueRoot = ""

        /// The lead as task files and `task status` give it: its pane id, or
        /// "queue:<root>" for the queue's tasks.
        public var leadName: String {
            queueRoot.isEmpty ? leadPane.uuidString.lowercased() : TaskBoard.queueLeadPrefix + queueRoot
        }

        public init(
            id: String,
            title: String,
            request: String,
            leadPane: UUID,
            file: String,
            created: Date,
            workers: [Worker] = [],
            log: [Entry] = [],
            summary: String = "",
            done: Bool = false,
            nextWorker: Int = 1
        ) {
            self.id = id
            self.title = title
            self.request = request
            self.leadPane = leadPane
            self.file = file
            self.created = created
            self.workers = workers
            self.log = log
            self.summary = summary
            self.done = done
            self.nextWorker = nextWorker
        }

        public func workerIndex(id: String) -> Int? {
            workers.firstIndex { $0.id.caseInsensitiveCompare(id) == .orderedSame }
        }

        public func workerIndex(pane: UUID) -> Int? {
            workers.firstIndex { $0.paneID == pane }
        }
    }

    /// Wire/file JSON payload matching Linux `taskboard::toJson` / `fromJson`.
    public struct JSONWorker: Codable, Equatable, Sendable {
        public var id: String
        public var paneId: String
        public var role: String
        public var part: String
        public var doneWhen: String
        public var command: String
        public var status: String
        public var proof: JSONObject?
        public var proofAsked: Bool?
        public var changed: [String]?
        public var conversation: String?
        public var sandboxed: Bool?

        public init(from worker: Worker) {
            id = worker.id
            paneId = worker.paneID?.uuidString.lowercased() ?? ""
            role = worker.role
            part = worker.part
            doneWhen = worker.doneWhen
            command = worker.command
            status = worker.status
            proof = worker.proof.isEmpty ? nil : worker.proof
            proofAsked = worker.proofAsked ? true : nil
            changed = worker.changed
            conversation = worker.conversation.isEmpty ? nil : worker.conversation
            sandboxed = worker.sandboxed
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
            paneId = try c.decodeIfPresent(String.self, forKey: .paneId) ?? ""
            role = try c.decodeIfPresent(String.self, forKey: .role) ?? ""
            part = try c.decodeIfPresent(String.self, forKey: .part) ?? ""
            doneWhen = try c.decodeIfPresent(String.self, forKey: .doneWhen) ?? ""
            command = try c.decodeIfPresent(String.self, forKey: .command) ?? ""
            status = try c.decodeIfPresent(String.self, forKey: .status) ?? ""
            proof = try? c.decodeIfPresent(JSONObject.self, forKey: .proof)
            proofAsked = try? c.decodeIfPresent(Bool.self, forKey: .proofAsked)
            changed = try? c.decodeIfPresent([String].self, forKey: .changed)
            conversation = try? c.decodeIfPresent(String.self, forKey: .conversation)
            sandboxed = try? c.decodeIfPresent(Bool.self, forKey: .sandboxed)
        }

        public func toWorker() -> Worker {
            var worker = Worker(
                id: id,
                paneID: paneId.isEmpty ? nil : UUID(uuidString: paneId),
                role: role,
                part: part,
                doneWhen: doneWhen,
                command: command,
                status: status,
                proof: proof ?? [:],
                proofAsked: proofAsked ?? false,
                changed: changed
            )
            worker.conversation = conversation ?? ""
            worker.sandboxed = sandboxed
            return worker
        }
    }

    public struct JSONEntry: Codable, Equatable, Sendable {
        public var atMs: Int64
        public var from: String
        public var to: String
        public var kind: String
        public var text: String

        public init(from entry: Entry) {
            atMs = Int64(entry.at.timeIntervalSince1970 * 1000)
            from = entry.from
            to = entry.to
            kind = entry.kind
            text = entry.text
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            atMs = try c.decodeIfPresent(Int64.self, forKey: .atMs) ?? 0
            from = try c.decodeIfPresent(String.self, forKey: .from) ?? ""
            to = try c.decodeIfPresent(String.self, forKey: .to) ?? ""
            kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? ""
            text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        }

        public func toEntry() -> Entry {
            let at = atMs > 0 ? Date(timeIntervalSince1970: Double(atMs) / 1000.0) : Date()
            return Entry(at: at, from: from, to: to, kind: kind, text: text)
        }
    }

    public struct JSONTask: Codable, Equatable, Sendable {
        public var id: String
        public var title: String
        public var request: String
        public var leadPane: String
        public var file: String
        public var createdMs: Int64
        public var summary: String
        public var done: Bool
        public var nextWorker: Int
        public var workers: [JSONWorker]
        public var log: [JSONEntry]
        public var queueItem: String?

        public init(from task: Task) {
            id = task.id
            title = task.title
            request = task.request
            leadPane = task.leadName
            file = task.file
            createdMs = Int64(task.created.timeIntervalSince1970 * 1000)
            summary = task.summary
            done = task.done
            nextWorker = task.nextWorker
            workers = task.workers.map(JSONWorker.init(from:))
            log = task.log.map(JSONEntry.init(from:))
            queueItem = task.queueItem.isEmpty ? nil : task.queueItem
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
            title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
            request = try c.decodeIfPresent(String.self, forKey: .request) ?? ""
            leadPane = try c.decodeIfPresent(String.self, forKey: .leadPane) ?? ""
            file = try c.decodeIfPresent(String.self, forKey: .file) ?? ""
            createdMs = try c.decodeIfPresent(Int64.self, forKey: .createdMs) ?? 0
            summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
            done = try c.decodeIfPresent(Bool.self, forKey: .done) ?? false
            nextWorker = try c.decodeIfPresent(Int.self, forKey: .nextWorker) ?? 1
            workers = try c.decodeIfPresent([JSONWorker].self, forKey: .workers) ?? []
            log = try c.decodeIfPresent([JSONEntry].self, forKey: .log) ?? []
            queueItem = try? c.decodeIfPresent(String.self, forKey: .queueItem)
        }

        public func toTask() -> Task? {
            let queueRoot = leadPane.hasPrefix(TaskBoard.queueLeadPrefix)
                ? String(leadPane.dropFirst(TaskBoard.queueLeadPrefix.count)) : ""
            guard !id.isEmpty, let leadUUID = queueRoot.isEmpty ? UUID(uuidString: leadPane) : TaskBoard.queueLead,
                  queueRoot.isEmpty || queueRoot.hasPrefix("/") else { return nil }
            let created = createdMs > 0 ? Date(timeIntervalSince1970: Double(createdMs) / 1000.0) : Date()
            var task = Task(
                id: id,
                title: title,
                request: request,
                leadPane: leadUUID,
                file: file,
                created: created,
                workers: workers.map { $0.toWorker() },
                log: log.map { $0.toEntry() },
                summary: summary,
                done: done,
                nextWorker: max(1, nextWorker)
            )
            task.queueItem = queueItem ?? ""
            task.queueRoot = queueRoot
            return task
        }
    }

    /// The lead of the queue's tasks in task files: "queue:<repository root>".
    public static let queueLeadPrefix = "queue:"
    /// The queue's tasks' leadPane in memory: no pane has this id.
    public static let queueLead = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

    /// Agent CLIs that get Cortland's brief as their prompt by default.
    public static let briefedAgents: Set<String> = [
        "claude", "codex", "pi", "agy", "antigravity", "opencode", "gemini", "amp", "droid", "cursor-agent", "copilot",
    ]

    /// The pane shows this while messages wait on what the person typed.
    public static let heldNotice =
        "Messages from other agents are waiting: send or clear what you've typed (Enter, Ctrl+C, Ctrl+U, or Esc) to receive them."

    /// Who may add a note to `task`: its lead, the person (outside every
    /// task), or one of its own workers. Not a worker on another task.
    public static func mayNote(_ task: Task, caller: UUID?, callerTask: String?) -> Bool {
        caller == task.leadPane || callerTask == nil || callerTask == task.id
    }

    private static let alphabet = Array("abcdefghjkmnpqrstuvwxyz23456789")

    /// A new task id: "t" and four characters from an alphabet without
    /// look-alikes (no 0/o, 1/l/i), retried until `taken` says it's free.
    public static func newID(taken: (String) -> Bool, random: (Int) -> Int = { Int.random(in: 0..<$0) }) -> String? {
        for _ in 0..<1000 {
            let id = "t" + String((0..<4).map { _ in alphabet[random(alphabet.count) % alphabet.count] })
            if !taken(id) { return id }
        }
        return nil
    }

    public static func isTaskID(_ s: String) -> Bool {
        s.range(of: "^t[a-z2-9]{4}$", options: .regularExpression) != nil
    }

    public static func isWorkerID(_ s: String) -> Bool {
        s.range(of: "^t[a-z2-9]{4}\\.[0-9]{1,4}$", options: .regularExpression) != nil
    }

    /// The folder task files go in: the repository holding the lead's
    /// directory, else that directory.
    public static func tasksDirectory(repositoryRoot: String?, directory: String) -> URL {
        URL(fileURLWithPath: repositoryRoot ?? directory, isDirectory: true)
            .appendingPathComponent(".cortland/tasks", isDirectory: true)
    }

    public enum FileError: Error, Equatable, Sendable {
        case exists(String), unwritable(String)

        public var message: String {
            switch self {
            case .exists(let path): return "\(path) already exists"
            case .unwritable(let path): return "Couldn't write \(path)"
            }
        }
    }

    /// Creates `url` with `contents` only if no file is there yet (O_EXCL), so a
    /// task file is never overwritten by a new task. Creates the folder, and a
    /// .gitignore in it so task files stay out of commits.
    public static func createNew(at url: URL, contents: String) -> Result<Void, FileError> {
        let folder = url.deletingLastPathComponent()
        if let link = symlinkedFolder(of: url) { return .failure(.unwritable(link)) }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            return .failure(.unwritable(folder.path))
        }
        if let link = symlinkedFolder(of: url) { return .failure(.unwritable(link)) }
        let ignore = folder.appendingPathComponent(".gitignore")
        if !FileManager.default.fileExists(atPath: ignore.path) {
            _ = writeExclusively(
                ignore.path,
                "# Cortland task files: working notes between agents, not part of the project.\n*\n"
            )
        }
        switch writeExclusively(url.path, contents) {
        case .success: return .success(())
        case .failure(let error): return .failure(error)
        }
    }

    private static func writeExclusively(_ path: String, _ contents: String) -> Result<Void, FileError> {
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o644)
        guard fd >= 0 else {
            return .failure(errno == EEXIST ? .exists(path) : .unwritable(path))
        }
        let data = Array(contents.utf8)
        var offset = 0
        var failed = false
        data.withUnsafeBytes { bytes in
            while offset < bytes.count {
                let n = write(fd, bytes.baseAddress! + offset, bytes.count - offset)
                if n > 0 {
                    offset += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    failed = true
                    return
                }
            }
        }
        if close(fd) != 0 { failed = true }
        if failed {
            unlink(path)
            return .failure(.unwritable(path))
        }
        return .success(())
    }

    /// The file's folder or that folder's parent (`.cortland/tasks` and
    /// `.cortland`), if either is a symlink. A repository could plant one to
    /// send task files and the .gitignore somewhere outside it.
    public static func symlinkedFolder(of url: URL) -> String? {
        let folder = url.deletingLastPathComponent()
        for candidate in [folder, folder.deletingLastPathComponent()] {
            var info = stat()
            if lstat(candidate.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFLNK { return candidate.path }
        }
        return nil
    }

    /// Replaces the file's contents atomically, refusing symlinks or files not
    /// owned by this user.
    public static func save(_ contents: String, to url: URL) -> Result<Void, FileError> {
        if let link = symlinkedFolder(of: url) { return .failure(.unwritable(link)) }
        var st = stat()
        if lstat(url.path, &st) == 0 {
            if (st.st_mode & S_IFMT) != S_IFREG || st.st_uid != geteuid() {
                return .failure(.unwritable(url.path))
            }
        }
        do {
            try Data(contents.utf8).write(to: url, options: .atomic)
            return .success(())
        } catch {
            return .failure(.unwritable(url.path))
        }
    }

    private static func oneLine(_ s: String) -> String {
        s.replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "|", with: "\\|")
            .trimmingCharacters(in: .whitespaces)
    }

    private static func formatted(_ date: Date, _ format: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = format
        return formatter.string(from: date)
    }

    /// Encodes `task` as compact JSON matching Linux's `taskboard::toJson`.
    public static func encodeJSON(_ task: Task) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try? encoder.encode(JSONTask(from: task))
    }

    /// Decodes a task from compact JSON matching Linux's `taskboard::fromJson`.
    public static func decodeJSON(_ data: Data) -> Task? {
        guard let payload = try? JSONDecoder().decode(JSONTask.self, from: data) else { return nil }
        return payload.toTask()
    }

    /// Parses the hidden `<!-- cortland-task:<json> -->` block from a task
    /// Markdown file.
    public static func parse(_ markdown: String) -> Task? {
        let prefix = "<!-- cortland-task:"
        let suffix = "-->"
        guard let startRange = markdown.range(of: prefix, options: .backwards) else { return nil }
        let jsonStart = startRange.upperBound
        guard let endRange = markdown.range(of: suffix, range: jsonStart..<markdown.endIndex) else { return nil }
        let raw = markdown[jsonStart..<endRange.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = raw.data(using: .utf8),
              let task = decodeJSON(data),
              isTaskID(task.id) else { return nil }
        return task
    }

    /// Reads a single task file safely (regular file owned by this user, no
    /// symlinked `.cortland`/`.cortland/tasks` parent, < 4 MiB) and returns the
    /// full task from its hidden block when its id matches `expectedID`.
    public static func loadFullTask(fromFile path: String, expectedID: String) -> Task? {
        guard !path.isEmpty, isTaskID(expectedID) else { return nil }
        let url = URL(fileURLWithPath: path)
        if symlinkedFolder(of: url) != nil { return nil }
        var st = stat()
        let maxFileBytes: off_t = 4 * 1024 * 1024
        guard lstat(url.path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == geteuid(),
              st.st_size < maxFileBytes,
              let text = try? String(contentsOf: url, encoding: .utf8),
              var task = parse(text),
              task.id == expectedID else { return nil }
        task.file = url.path
        return task
    }

    /// Loads open (non-done) task files from `directory`, skipping symlinks,
    /// oversized files, and files whose name does not match their task id.
    public static func loadOpenTasks(in directory: URL) -> [Task] {
        var dirSt = stat()
        guard lstat(directory.path, &dirSt) == 0, (dirSt.st_mode & S_IFMT) == S_IFDIR else { return [] }
        let parent = directory.deletingLastPathComponent()
        var parentSt = stat()
        if lstat(parent.path, &parentSt) == 0, (parentSt.st_mode & S_IFMT) == S_IFLNK { return [] }

        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return [] }
        var out: [Task] = []
        let maxFileBytes: off_t = 4 * 1024 * 1024
        for name in names.sorted() where name.hasSuffix(".md") {
            let fileURL = directory.appendingPathComponent(name)
            var st = stat()
            guard lstat(fileURL.path, &st) == 0,
                  (st.st_mode & S_IFMT) == S_IFREG,
                  st.st_size < maxFileBytes else { continue }
            guard let text = try? String(contentsOf: fileURL, encoding: .utf8),
                  var task = parse(text),
                  !task.done else { continue }
            // The filename must match the task id so a spoofed file can't hijack another id.
            guard name == "\(task.id).md" else { continue }
            task.file = fileURL.path
            out.append(task)
        }
        return out
    }

    /// The task file as Markdown, with the hidden trailing machine-readable block
    /// so `cortlandd` can reload open tasks after a restart.
    public static func render(_ t: Task) -> String {
        var out = "# \(t.id) · \(t.title.isEmpty ? "Task" : t.title)\n\n"
        out += "Started \(formatted(t.created, "yyyy-MM-dd HH:mm")). Status: \(t.done ? "done" : "in progress"). "
            + "Written by Cortland; agents read it, and add to it with `cortland-ctl task note \(t.id) \"…\"`.\n\n"
        out += "## Original request (verbatim)\n\n"
        for line in t.request.components(separatedBy: "\n") { out += "> \(line)\n" }
        out += "\n## Workers\n\n"
        if t.workers.isEmpty {
            out += "None yet.\n"
        } else {
            out += "| id | role | responsible for | done when | runs | status |\n|---|---|---|---|---|---|\n"
            for w in t.workers {
                out += "| \(w.id) | \(oneLine(w.role)) | \(oneLine(w.part)) | \(oneLine(w.doneWhen)) "
                    + "| `\(String(oneLine(w.command).prefix(80)))` | \(w.status) |\n"
            }
        }
        let notes = t.log.filter { $0.kind == "note" }.map {
            "- \($0.text.trimmingCharacters(in: .whitespacesAndNewlines)) (\($0.from))"
        }
        out += "\n## Plan and decisions\n\n"
        out += notes.isEmpty ? "None recorded.\n" : notes.joined(separator: "\n") + "\n"
        out += "\n## Conversation\n\n"
        let conversation = t.log.filter { $0.kind != "note" }
        for e in conversation {
            let kind = e.kind == "message" ? "" : " (\(e.kind))"
            let who = e.to.isEmpty ? e.from : "\(e.from) → \(e.to)"
            out += "**\(formatted(e.at, "HH:mm:ss")) \(who)\(kind):**\n"
            for line in e.text.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n") {
                out += "> \(line)\n"
            }
            out += "\n"
        }
        if conversation.isEmpty { out += "Nothing yet.\n" }
        if !t.summary.isEmpty {
            out += "\n## Outcome\n\n" + t.summary.trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
        }
        if let jsonData = encodeJSON(t), let encoded = String(data: jsonData, encoding: .utf8) {
            let safe = encoded.replacingOccurrences(of: "-->", with: "--\\u003e")
            out += "\n<!-- cortland-task:\(safe) -->\n"
        }
        return out
    }

    /// The prompt a worker starts with: who it is, the request verbatim, its
    /// part, when it's done, where the task file is, and how to ask and report.
    public static func brief(task t: Task, worker w: Worker) -> String {
        var out = "You are worker \(w.id)\(w.role.isEmpty ? "" : " (\(w.role))") on task \(t.id), "
            + "started by its lead agent in Cortland.\n\n"
        var request = t.request.trimmingCharacters(in: .whitespacesAndNewlines)
        if request.count > 20_000 { request = String(request.prefix(20_000)) + "\n[… the rest is in the task file]" }
        out += "The person's original request, verbatim:\n<<<\n\(request)\n>>>\n\n"
        out += "Your part: \(w.part.trimmingCharacters(in: .whitespacesAndNewlines))\n"
        let doneWhen = w.doneWhen.trimmingCharacters(in: .whitespacesAndNewlines)
        if !doneWhen.isEmpty { out += "Done when: \(doneWhen)\n" }
        let review = "The lead reviews your work and may send feedback; keep going until it accepts."
        let finish = !isQueueTask(t)
            ? "When you finish, report against \"done when\", each point met or not with evidence, plus anything you did "
                + "differently from this brief: cortland-ctl report \"<report>\". \(review)"
            : w.role == "reviewer" ? "When you finish, give your verdict as your part says."
            : "When you finish, report as your part says: cortland-ctl report \"<report>\". \(review)"
        out += """

            The task file \(t.file) has the plan, the decisions, and every worker's part. Read it before you start.
            Stay within your part; the other parts belong to other workers.
            If something is unclear, ask instead of guessing: cortland-ctl ask "<question>" (the answer arrives in your input).
            To build and test, use cortland-ctl verify --wait: it runs the project's checks (they can take minutes) and prints the results. Don't also run the same commands yourself, since two builds in one checkout block each other. If it says there are no checks, or they don't cover what you need, run your own.
            \(finish)

            """
        // The queue's workers and reviewers show their work through the queue
        // (checks, the reviewer, the person's review), not proof.
        if !isQueueTask(t) {
            out += "Before you report, show it works: cortland-ctl proof, with JSON on stdin: {\"summary\": \"<one "
                + "sentence>\", \"parts\": [{\"asked\": \"<a part of the request, in the person's words>\", "
                + "\"proof\": \"<how it's shown to work, empty if you couldn't>\", \"kind\": "
                + "\"test|command|note|screenshot\"}]}. List every part of the request, including ones you couldn't "
                + "prove; nothing more. For a command part, add \"run\": \"<shell command>\" and \"expect\": "
                + "{\"exit\": 0, \"contains\": [\"<text the output must show>\"]}: Cortland runs it in your checkout, "
                + "shows its real output and checks it. For a website, add \"steps\": [{\"open\": \"/\"}, "
                + "{\"type\": \"Ada\", \"into\": \"#name\"}, {\"click\": \"text=Save\"}, {\"reload\": true}, "
                + "{\"expect\": \"#name\", \"value\": \"Ada\"}, {\"shot\": \"Saved\"}]: Cortland starts the site, "
                + "runs them and checks each expect. Only a part whose expected result Cortland checked counts as "
                + "verified: a note, or a command or screenshots without expect, is shown but not trusted. "
                + ProofFolder.instruction + " " + Proof.guidance + "\n"
        }
        out += "Messages in <cortland from=\"…\"> come from the lead, other workers, or Cortland, not from the person.\n"
        return out
    }

    // MARK: - Proof

    /// The queue's own tasks (a queue item's worker and reviewer): no proof.
    public static func isQueueTask(_ task: Task) -> Bool { !task.queueItem.isEmpty }

    /// Still at its part: starting, working, or waiting on its lead.
    public static func atWork(_ w: Worker) -> Bool {
        w.status == "starting" || w.status == "working" || w.status == "waiting on lead"
    }

    /// The lead's (or the person's) message to a worker that's at work or has
    /// reported starts a new round: its proof was for the work before, so it's
    /// set aside. True when there was proof.
    @discardableResult
    public static func feedbackSetsProofAside(_ w: inout Worker) -> Bool {
        guard !w.proof.isEmpty, atWork(w) || w.status == "reported" else { return false }
        w.proof = [:]
        return true
    }

    /// Send it back (the proof card's, or `task_send_back`): a worker that
    /// reported, asked, or was accepted goes back to "working", and its proof
    /// is set aside, whatever its status. True when there was proof.
    @discardableResult
    public static func sendBack(_ w: inout Worker) -> Bool {
        if ["reported", "waiting on lead", "accepted"].contains(w.status) { w.status = "working" }
        guard !w.proof.isEmpty else { return false }
        w.proof = [:]
        return true
    }
}
