import CortlandCore
import CortlandDaemonProtocol
import Foundation

// What a remote client reads to review an item without the desktop (the Linux
// cortlandd's daemonqueue_read.cpp): queue_item_diff's and
// queue_evidence_read's whole replies, off the loop. Both change nothing: no
// checkout, worktree or fetch. What they read was written by an agent, so
// neither is trusted: git runs no program for it, and an evidence file is
// opened without following a link.
extension QI {
    private static let maxPatchBytes = 512 * 1024
    /// `files`: at most so many, and so much of their paths.
    private static let maxFiles = 5000
    private static let maxPathBytes = 1024 * 1024
    /// What git may say to list them.
    private static let maxListBytes = 32 * 1024 * 1024
    /// The commits as they are, not what a replacement ref an agent made says
    /// they are; and what a partial clone lacks isn't fetched.
    private static let readEnv = ["GIT_NO_REPLACE_OBJECTS": "1", "GIT_NO_LAZY_FETCH": "1"]

    private struct Changed {
        var path = ""
        /// Renamed: from.
        var oldPath = ""
        var status = ""
        var added = 0
        var deleted = 0
        var binary = false

        var json: JSONValue {
            var o: [String: JSONValue] = ["path": .string(path), "status": .string(status), "added": .number(Double(added)),
                                          "deleted": .number(Double(deleted)), "binary": .bool(binary)]
            if !oldPath.isEmpty { o["old_path"] = .string(oldPath) }
            return .object(o)
        }
    }

    private static func statusName(_ letter: Character?) -> String {
        switch letter {
        case "A": return "added"
        case "D": return "deleted"
        case "R": return "renamed"
        case "T": return "type_changed"
        default: return "modified"
        }
    }

    /// `diff-tree -z --raw --numstat`: every file's ":modes ids status", path
    /// (two for a rename), then every file's "added, deleted, path" ("-" for
    /// binary; a rename's path is empty, its two follow). Names are compared
    /// as bytes: Swift calls two spellings of an accent equal.
    private static func parseChanged(_ out: String) -> [Changed] {
        var files: [Changed] = []
        var at: [Data: Int] = [:]
        let f = out.utf8.split(separator: 0, omittingEmptySubsequences: false).map { String(Substring($0)) }
        func field(_ i: Int) -> String { i < f.count ? f[i] : "" }
        var i = 0
        while i < f.count {
            defer { i += 1 }
            if f[i].hasPrefix(":") {
                let letter = f[i].split(separator: " ").dropFirst(4).first?.first
                var c = Changed(status: statusName(letter))
                if letter == "R" {
                    i += 1
                    c.oldPath = field(i)
                }
                i += 1
                c.path = field(i)
                at[Data(c.path.utf8)] = files.count
                files.append(c)
                continue
            }
            let parts = f[i].utf8.split(separator: UInt8(ascii: "\t"), maxSplits: 2, omittingEmptySubsequences: false)
                .map { String(Substring($0)) }
            guard parts.count == 3, !parts[0].isEmpty, !parts[1].isEmpty else { continue }
            var path = parts[2]
            if path.isEmpty {
                path = field(i + 2)
                i += 2
            }
            guard let known = at[Data(path.utf8)] else { continue }
            files[known].binary = parts[0] == "-"
            files[known].added = Int(parts[0]) ?? 0
            files[known].deleted = Int(parts[1]) ?? 0
        }
        return files
    }

    /// Only this file, by its exact name: never a pattern, and not what's in a
    /// folder of that name (a file replaced by a folder, or the other way round).
    private static func pathspecs(_ c: Changed) -> [String] {
        let names = c.oldPath.isEmpty ? [c.path] : [c.path, c.oldPath]
        // Renamed into a folder of its own name: that one is wanted.
        let folders = names.map { $0 + "/" }.filter { folder in !names.contains { $0.utf8.starts(with: folder.utf8) } }
        return names.map { ":(top,literal)" + $0 } + folders.map { ":(top,exclude,literal)" + $0 }
    }

    /// At most `max` bytes of `text`, whole lines.
    private static func wholeLines(_ text: String, max: Int) -> (text: String, cut: Bool) {
        let bytes = Array(text.utf8)
        if bytes.count <= max { return (text, false) }
        let end = bytes[..<max].lastIndex(of: UInt8(ascii: "\n")).map { $0 + 1 } ?? 0
        return (String(decoding: bytes[..<end], as: UTF8.self), true)
    }

    /// queue_item_diff. `path`: only that file's patch.
    static func itemDiff(_ root: String, _ id: String, path: String?) -> [String: JSONValue] {
        let it: QueueItem
        switch Queue.loadItem(Queue.queueDir(root), id) {
        case .failure(let e): return ipcFail(e.message.isEmpty ? "No queue item \(id) in \(root)" : e.message)
        case .success(let found): it = found
        }
        if it.branch.isEmpty { return ipcFail("\(id) has no branch yet, so there's no diff") }
        // Both ends resolved once: the branch or its base may move meanwhile.
        let commit = branchCommit(root, "refs/heads/" + it.branch)
        if commit.isEmpty { return ipcFail("\(id)'s branch \(it.branch) is gone, so there's no diff") }
        if it.base.isEmpty { return ipcFail("\(id) has no base branch recorded, so there's no diff") }
        let baseCommit = branchCommit(root, it.base)
        if baseCommit.isEmpty { return ipcFail("\(id)'s base \(it.base) is gone, so there's no diff") }
        // Where the branch left its base, as `base...branch` has it.
        let mb = BGProcess.git(root, ["merge-base", baseCommit, commit], env: readEnv)
        let from = mb.out.split(separator: "\n").first.map(String.init) ?? ""
        guard mb.ok, Queue.isCommitId(from) else {
            return ipcFail("\(id)'s branch \(it.branch) and its base \(it.base) have no commit in common, so there's no diff")
        }

        // diff-tree: two commits, no index or working tree, and none of the
        // person's display settings.
        func diff(_ what: [String], only: [String] = [], max: Int) -> BGRun {
            BGProcess.git(root, ["diff-tree", "-r", "-M", "--no-ext-diff", "--no-textconv", "--no-color",
                                 "--ignore-submodules=none", "--submodule=short", "--src-prefix=a/", "--dst-prefix=b/"]
                              + what + [from, commit, "--"] + only, env: readEnv, headBytes: max)
        }
        func failed(_ g: BGRun) -> [String: JSONValue] { ipcFail("Couldn't read \(id)'s diff: \(lastLine(g.err, "git failed"))") }
        let list = diff(["-z", "--raw", "--numstat"], max: maxListBytes)
        if !list.ok { return failed(list) }
        if list.cut { return ipcFail("\(id) changes too many files to list") }
        let files = parseChanged(list.out)

        var only: [String] = []
        if let path {
            guard let one = files.first(where: { $0.path.utf8.elementsEqual(path.utf8) }) else {
                return ipcFail("\(path) isn't a file \(id) changes")
            }
            only = pathspecs(one)
        }
        // One byte more than is sent, so a patch of just that size isn't called cut.
        let p = diff(["-p"], only: only, max: maxPatchBytes + 1)
        if !p.ok { return failed(p) }
        let patch = wholeLines(p.out, max: maxPatchBytes)

        var listed: [JSONValue] = []
        var bytes = 0
        for c in files {
            bytes += c.path.utf8.count + c.oldPath.utf8.count
            if listed.count >= maxFiles || bytes > maxPathBytes { break }
            listed.append(c.json)
        }
        var res: [String: JSONValue] = ["commit": .string(commit), "base": .string(it.base), "files": .array(listed),
                                        "patch": .string(patch.text), "truncated": .bool(p.cut || patch.cut)]
        if listed.count < files.count { res["files_total"] = .number(Double(files.count)) }
        return ipcOk(res)
    }

    /// queue_evidence_read.
    static func evidenceRead(_ root: String, _ id: String, name: String) -> [String: JSONValue] {
        let qdir = Queue.queueDir(root)
        if case .failure(let e) = Queue.loadItem(qdir, id) {
            return ipcFail(e.message.isEmpty ? "No queue item \(id) in \(root)" : e.message)
        }
        // Only what's listed, by the name it's listed under: never a path.
        guard !name.isEmpty, Queue.evidence(qdir, id).contains(where: { $0.name.utf8.elementsEqual(name.utf8) }) else {
            return ipcFail("\(id) has no evidence file named \"\(name)\"")
        }
        let kind = Queue.evidenceKind(name), mime = Queue.evidenceMime(name)
        if mime.isEmpty { return ipcFail("Only pictures and text can be read here: \(name) is of kind \"\(kind)\"") }
        switch Queue.readEvidence(qdir, id, name) {
        case .failure(let e): return ipcFail("Couldn't read \(name): \(e.message)")
        case .success(let data):
            return ipcOk(["name": .string(name), "kind": .string(kind), "size": .number(Double(data.count)),
                          "mime": .string(mime), "data": .string(data.base64EncodedString())])
        }
    }
}
