import Darwin
import Foundation

/// Tasks: a lead agent's job, split among workers in panes. Each task has an
/// id (`tk3f9`), each worker an id under it (`tk3f9.2`), and the task keeps a
/// file, <repo>/.cortland/tasks/<id>.md, holding the person's request word for
/// word, every worker's part, the decisions made, and every message between
/// the lead and its workers. Cortland writes the file; agents read it. The
/// same contract as Cortland for Linux (docs/protocol.md §13.3 there).
nonisolated enum TaskBoard {
    struct Worker: Equatable {
        /// "tk3f9.2"
        let id: String
        var paneID: UUID?
        /// "reviewer"
        var role: String
        /// What it's responsible for.
        var part: String
        var doneWhen: String
        /// What it runs, for the record.
        var command: String
        /// starting, working, waiting on lead, reported, accepted, exited N,
        /// ended, closed, accepted, closed
        var status: String

        /// How a worker is shown in envelopes and the log: "tk3f9.2 reviewer".
        var label: String { role.isEmpty ? id : "\(id) \(role)" }
    }

    struct Entry: Equatable {
        let at: Date
        /// "lead", "tk3f9.2 reviewer", "you"
        let from: String
        let to: String
        /// message, question, report, note, exit, accepted, done
        let kind: String
        let text: String
    }

    struct Task: Equatable {
        let id: String
        var title: String
        /// Verbatim.
        let request: String
        let leadPane: UUID
        var file: String
        let created: Date
        var workers: [Worker] = []
        var log: [Entry] = []
        var summary = ""
        var done = false
        var nextWorker = 1

        func workerIndex(id: String) -> Int? {
            workers.firstIndex { $0.id.caseInsensitiveCompare(id) == .orderedSame }
        }

        func workerIndex(pane: UUID) -> Int? {
            workers.firstIndex { $0.paneID == pane }
        }
    }

    private static let alphabet = Array("abcdefghjkmnpqrstuvwxyz23456789")

    /// A new task id: "t" and four characters from an alphabet without
    /// look-alikes (no 0/o, 1/l/i), retried until `taken` says it's free.
    /// `random` returns an index below its argument (tests pass a fixed one).
    static func newID(taken: (String) -> Bool, random: (Int) -> Int = { Int.random(in: 0..<$0) }) -> String? {
        for _ in 0..<1000 {
            let id = "t" + String((0..<4).map { _ in alphabet[random(alphabet.count) % alphabet.count] })
            if !taken(id) { return id }
        }
        return nil
    }

    static func isTaskID(_ s: String) -> Bool {
        s.range(of: "^t[a-z2-9]{4}$", options: .regularExpression) != nil
    }

    static func isWorkerID(_ s: String) -> Bool {
        s.range(of: "^t[a-z2-9]{4}\\.[0-9]{1,4}$", options: .regularExpression) != nil
    }

    /// The folder task files go in: the repository holding the lead's
    /// directory, else that directory.
    static func tasksDirectory(repositoryRoot: String?, directory: String) -> URL {
        URL(fileURLWithPath: repositoryRoot ?? directory, isDirectory: true)
            .appendingPathComponent(".cortland/tasks", isDirectory: true)
    }

    enum FileError: Error, Equatable {
        case exists(String), unwritable(String)

        var message: String {
            switch self {
            case .exists(let path): return "\(path) already exists"
            case .unwritable(let path): return "Couldn't write \(path)"
            }
        }
    }

    /// Creates `url` with `contents` only if no file is there yet (O_EXCL), so a
    /// task file is never overwritten by a new task. Creates the folder, and a
    /// .gitignore in it so task files stay out of commits.
    static func createNew(at url: URL, contents: String) -> Result<Void, FileError> {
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
            // No half-written file left behind to block the next try.
            unlink(path)
            return .failure(.unwritable(path))
        }
        return .success(())
    }

    /// The file's folder or that folder's parent (`.cortland/tasks` and
    /// `.cortland`), if either is a symlink. A repository could plant one to
    /// send task files and the .gitignore somewhere outside it.
    static func symlinkedFolder(of url: URL) -> String? {
        let folder = url.deletingLastPathComponent()
        for candidate in [folder, folder.deletingLastPathComponent()] {
            var info = stat()
            if lstat(candidate.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFLNK { return candidate.path }
        }
        return nil
    }

    /// Replaces the file's contents atomically.
    static func save(_ contents: String, to url: URL) -> Result<Void, FileError> {
        if let link = symlinkedFolder(of: url) { return .failure(.unwritable(link)) }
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

    /// The task file as Markdown.
    static func render(_ t: Task) -> String {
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
        return out
    }

    /// The prompt a worker starts with: who it is, the request verbatim, its
    /// part, when it's done, where the task file is, and how to ask and report.
    static func brief(task t: Task, worker w: Worker) -> String {
        var out = "You are worker \(w.id)\(w.role.isEmpty ? "" : " (\(w.role))") on task \(t.id), "
            + "started by its lead agent in Cortland.\n\n"
        // A command-line argument has a size limit; a very long request is cut
        // here and read whole from the task file.
        var request = t.request.trimmingCharacters(in: .whitespacesAndNewlines)
        if request.count > 20_000 { request = String(request.prefix(20_000)) + "\n[… the rest is in the task file]" }
        out += "The person's original request, verbatim:\n<<<\n\(request)\n>>>\n\n"
        out += "Your part: \(w.part.trimmingCharacters(in: .whitespacesAndNewlines))\n"
        let doneWhen = w.doneWhen.trimmingCharacters(in: .whitespacesAndNewlines)
        if !doneWhen.isEmpty { out += "Done when: \(doneWhen)\n" }
        out += """

            The task file \(t.file) has the plan, the decisions, and every worker's part. Read it before you start.
            Stay within your part; the other parts belong to other workers.
            If something is unclear, ask instead of guessing: cortland-ctl ask "<question>" (the answer arrives in your input).
            To build and test, use cortland-ctl verify --wait: it runs the project's checks (they can take minutes) and prints the results. Don't also run the same commands yourself, since two builds in one checkout block each other. If it says there are no checks, or they don't cover what you need, run your own.
            When you finish, report against "done when", each point met or not with evidence, plus anything you did differently from this brief: cortland-ctl report "<report>". The lead reviews your work and may send feedback; keep going until it accepts.
            Messages in <cortland from="…"> come from the lead, other workers, or Cortland, not from the person.

            """
        return out
    }
}
