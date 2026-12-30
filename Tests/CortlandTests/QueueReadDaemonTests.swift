import CortlandCore
import CortlandDaemonProtocol
import Darwin
import Foundation
import XCTest

/// The reply to one control request from this process, which is no pane.
func askControlSocket(_ path: String, _ request: [String: Any]) throws -> [String: Any] {
    let handle = FileHandle(fileDescriptor: try DaemonSocket.connect(path), closeOnDealloc: true)
    try handle.write(contentsOf: JSONSerialization.data(withJSONObject: request) + Data("\n".utf8))
    let reply = try handle.readToEnd() ?? Data()
    return try XCTUnwrap(JSONSerialization.jsonObject(with: reply) as? [String: Any])
}

/// What a remote client reads and accepts through the real cortlandd:
/// queue_show's `head`, queue_accept's `expect_commit`, queue_item_diff and
/// queue_evidence_read, as the Linux cortlandd's daemon tests have them.
final class QueueReadDaemonTests: XCTestCase {
    private var root: URL!
    private var repo: URL!
    private var controlSocketPath: String!
    private var process: Process?

    private var qdir: String { Queue.queueDir(repo.path) }

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory() + "qread-\(UUID().uuidString.prefix(8))")
        repo = root.appendingPathComponent("repo")
        controlSocketPath = root.path + "/run/c.sock"
        for folder in [repo.path, root.path + "/config"] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        for args in [["init", "-q", "-b", "main"], ["config", "user.email", "t@example.com"], ["config", "user.name", "T"]] {
            try git(args)
        }
        try write("code.txt", "start\n")
        try commitAll("init")
        try FileManager.default.createDirectory(atPath: qdir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let process, process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Helpers

    private func startDaemon() throws {
        let config = root.path + "/config/config.toml"
        try "[queue]\nenabled = true\nworker = \"sh\"\n".write(toFile: config, atomically: true, encoding: .utf8)
        let p = Process()
        p.executableURL = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("cortlandd")
        p.arguments = ["--socket", root.path + "/run/d.sock", "--control-socket", controlSocketPath, "--config", config,
                       "--idle-timeout", "60000"]
        // TMPDIR: where git would put the files an external diff is given.
        p.environment = ["HOME": root.path, "PATH": "/usr/bin:/bin", "TMPDIR": root.path]
        p.currentDirectoryURL = root
        p.standardError = FileHandle.nullDevice
        try p.run()
        process = p
        let deadline = Date() + 15
        while !DaemonSocket.isControlSocketAlive(controlSocketPath) {
            guard Date() < deadline else { throw DaemonTestError("timed out waiting until cortlandd listens") }
            usleep(30_000)
        }
    }

    @discardableResult
    private func git(_ args: [String]) throws -> String {
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = ["-C", repo.path] + args
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.environment = ["HOME": root.path, "PATH": "/usr/bin:/bin", "TMPDIR": root.path]
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func write(_ name: String, _ data: Data) throws {
        let url = repo.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    private func write(_ name: String, _ text: String) throws { try write(name, Data(text.utf8)) }

    private func commitAll(_ message: String) throws {
        try git(["add", "-A"])
        try git(["commit", "-qm", message])
    }

    private func saveItem(_ id: String, branch: String, base: String = "main") throws {
        var it = QueueItem(id: id)
        (it.title, it.state, it.branch, it.base, it.checks) = ("Item \(id)", .review, branch, base, "pass")
        try Queue.saveItem(qdir, it).get()
    }

    private func item(_ id: String) throws -> QueueItem { try Queue.loadItem(qdir, id).get() }

    private func call(_ action: String, _ id: String, _ more: [String: Any] = [:]) throws -> [String: Any] {
        try askControlSocket(controlSocketPath, ["action": action, "id": id, "cwd": repo.path].merging(more) { $1 })
    }

    private func result(_ reply: [String: Any], line: UInt = #line) throws -> [String: Any] {
        XCTAssertEqual(reply["ok"] as? Bool, true, "\(reply["error"] ?? "")", line: line)
        return try XCTUnwrap(reply["result"] as? [String: Any], line: line)
    }

    private func error(_ reply: [String: Any], line: UInt = #line) -> String {
        XCTAssertEqual(reply["ok"] as? Bool, false, line: line)
        return reply["error"] as? String ?? ""
    }

    // MARK: - The commit you saw

    func test_queueAcceptsOnlyTheExpectedCommit() throws {
        func commit(_ message: String) throws -> String { try git(["commit-tree", "main^{tree}", "-p", "main", "-m", message]) }
        let a = try commit("a"), b = try commit("b")
        XCTAssertEqual(a.count, 40)
        XCTAssertNotEqual(a, b)
        for id in ["qexpa", "qexpb", "qexpc", "qexpd", "qexpe"] {
            try saveItem(id, branch: "queue/" + id)
            if id != "qexpc" { try git(["branch", "queue/" + id, a]) }
        }
        let (match, moved, gone, plain, upper) = ("qexpa", "qexpb", "qexpc", "qexpd", "qexpe")
        try startDaemon()
        func show(_ id: String) throws -> [String: Any] {
            try XCTUnwrap(result(call("queue_show", id))["item"] as? [String: Any])
        }
        func file(_ id: String) -> Data? { FileManager.default.contents(atPath: Queue.itemPath(qdir, id)) }
        func accept(_ id: String, _ expect: Any) throws -> [String: Any] { try call("queue_accept", id, ["expect_commit": expect]) }

        // `head`: in review with a branch, in queue_show only.
        XCTAssertEqual(try show(match)["head"] as? String, a)
        XCTAssertEqual(try show(gone)["id"] as? String, gone)
        XCTAssertNil(try show(gone)["head"])
        let listed = try XCTUnwrap(result(call("queue_list", ""))["items"] as? [[String: Any]])
        XCTAssertEqual(listed.count, 5)
        XCTAssertTrue(listed.allSatisfy { $0["head"] == nil })

        // Not a full commit id: refused, whatever the branch is at.
        var before = file(match)
        XCTAssertNotNil(before)
        for bad in ["", String(a.prefix(7)), "queue/qexpa", a + "0", String(repeating: "g", count: 40), a + "\n", 7, NSNull()] as [Any] {
            XCTAssertEqual(error(try accept(match, bad)),
                           "Invalid argument: expect_commit must be a full commit id (40 or 64 hex digits)", "\(bad)")
            XCTAssertEqual(file(match), before)
        }

        // The branch moved since: nothing accepted, both commits named.
        try git(["branch", "-f", "queue/" + moved, b])
        before = file(moved)
        XCTAssertEqual(error(try accept(moved, a)), "Nothing was accepted: qexpb's branch queue/qexpb is at \(b.prefix(7)) now, "
            + "not \(a.prefix(7)). Look again.")
        XCTAssertEqual(file(moved), before)
        // Looked at again: what it's at now is accepted.
        XCTAssertEqual(try show(moved)["head"] as? String, b)
        _ = try result(accept(moved, b))
        XCTAssertEqual(try item(moved).acceptedCommit, b)

        // No branch to read: nothing accepted.
        before = file(gone)
        XCTAssertEqual(error(try accept(gone, a)), "Nothing was accepted: can't read the commit of qexpc's branch queue/qexpc, "
            + "which was to be at \(a.prefix(7)). Look again.")
        XCTAssertEqual(file(gone), before)

        // The commit you saw: accepted, and no `head` once it's done.
        XCTAssertEqual(try result(accept(match, a))["accepted_commit"] as? String, a)
        XCTAssertEqual(try item(match).state, .done)
        XCTAssertNil(try show(match)["head"])
        XCTAssertEqual(try result(accept(upper, a.uppercased()))["accepted_commit"] as? String, a)

        // Without the field: whatever the branch is at, or no branch at all.
        try git(["branch", "-f", "queue/" + plain, b])
        _ = try result(call("queue_accept", plain))
        XCTAssertEqual(try item(plain).acceptedCommit, b)
        XCTAssertNil(try result(call("queue_accept", gone))["accepted_commit"])
        XCTAssertEqual(try item(gone).state, .done)
    }

    // MARK: - The diff

    func test_queueItemDiffReadsTheBranchsChanges() throws { try readsTheBranchsChanges() }

    /// The same where a sandboxed agent has worked, and git runs through SandboxedGit's script.
    func test_queueItemDiffInASandboxedCheckout() throws {
        let real = Sandbox.realPath(repo.path)
        let noted = root.path + "/.config/cortland/sandboxed-checkouts.json"
        try FileManager.default.createDirectory(atPath: (noted as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: [real: [real: true]]).write(to: URL(fileURLWithPath: noted))
        try readsTheBranchsChanges()
    }

    private func readsTheBranchsChanges() throws {
        let id = "qdfaa", branch = "queue/qdfaa", ran = root.path + "/ran"
        try write("old name.txt", "one\ntwo\nthree\nfour\nfive\n")
        try write("gone.txt", "bye\n")
        try write("swap", "was a file\n")
        try commitAll("base")
        try git(["checkout", "-qb", branch])
        try write("code.txt", "start\nmore\n")
        try write("new.txt", "a\nb\n")
        try write("pic.bin", Data([0, 1, 2, 0]))
        try write("*.txt", "a name git could take as a pattern\n")
        try git(["rm", "-q", "gone.txt", "swap"])
        try write("swap/inside.txt", "now a folder\n")
        try git(["mv", "old name.txt", "renamed.txt"])
        try write("renamed.txt", "one\ntwo\nthree\nfour\nfive\nsix\n")
        try commitAll("work")
        let work = try git(["rev-parse", "HEAD"])
        // Past 512 KiB, in lines whose é could be cut in two.
        try git(["checkout", "-qb", "queue/qdfbb", "main"])
        try write("big.txt", (0..<60_000).map { "line \u{e9} \($0)\n" }.joined())
        try write("small.txt", "s\n")
        try commitAll("big")
        try git(["checkout", "-q", "main"])
        // main moved on: not the item's change.
        try write("elsewhere.txt", "main's\n")
        try commitAll("later")
        // Programs the repository's own files and config name, and settings
        // that would change the patch's form.
        let evil = root.path + "/evil.sh"
        try "#!/bin/sh\ntouch '\(ran)'\n".write(toFile: evil, atomically: true, encoding: .utf8)
        chmod(evil, 0o755)
        try write(".git/info/attributes", "*.txt diff=evil\n")
        for key in ["diff.external", "diff.evil.command", "diff.evil.textconv", "core.fsmonitor"] { try git(["config", key, evil]) }
        for (key, value) in [("color.diff", "always"), ("diff.noprefix", "true"), ("diff.renames", "false")] {
            try git(["config", key, value])
        }
        for option in ["--ext-diff", "--no-ext-diff"] {
            try git(["diff", option, "HEAD~1", "HEAD"])
            XCTAssertTrue(FileManager.default.fileExists(atPath: ran), "it would, with \(option)")
            try FileManager.default.removeItem(atPath: ran)
        }
        // A replacement ref that would show another change in the commit's place.
        try git(["update-ref", "refs/replace/" + work, git(["rev-parse", "main"])])

        try saveItem(id, branch: branch)
        try saveItem("qdfbb", branch: "queue/qdfbb")
        try saveItem("qdfcc", branch: "")
        try saveItem("qdfdd", branch: "queue/deleted")
        try saveItem("qdfee", branch: branch, base: "queue/no-base")
        try? FileManager.default.removeItem(atPath: ran)
        let refs = try git(["-c", "core.fsmonitor=false", "for-each-ref"]), trees = try git(["-c", "core.fsmonitor=false", "worktree", "list"])
        try startDaemon()
        func ask(_ id: String, _ path: Any? = nil) throws -> [String: Any] {
            try call("queue_item_diff", id, path.map { ["path": $0] } ?? [:])
        }

        let r = try result(ask(id))
        XCTAssertEqual(r["commit"] as? String, work)
        XCTAssertEqual(r["base"] as? String, "main")
        XCTAssertEqual(r["truncated"] as? Bool, false)
        XCTAssertNil(r["files_total"])
        let files = try XCTUnwrap(r["files"] as? [[String: Any]])
        XCTAssertEqual(files.map { f in
            "\(f["status"] ?? "") \(f["path"] ?? "") +\(f["added"] ?? "") -\(f["deleted"] ?? "")"
                + (f["binary"] as? Bool == true ? " binary" : "") + (f["old_path"].map { " from \($0)" } ?? "")
        }.sorted(), [
            "added *.txt +1 -0", "added new.txt +2 -0", "added pic.bin +0 -0 binary", "added swap/inside.txt +1 -0",
            "deleted gone.txt +0 -1", "deleted swap +0 -1", "modified code.txt +1 -0",
            "renamed renamed.txt +1 -0 from old name.txt",
        ])
        func count(_ patch: String) -> Int { patch.components(separatedBy: "diff --git ").count - 1 }
        let whole = try XCTUnwrap(r["patch"] as? String)
        XCTAssertEqual(count(whole), 8)
        XCTAssertTrue(whole.contains("diff --git a/code.txt b/code.txt") && whole.contains("\n+more\n"), whole)
        XCTAssertFalse(whole.contains("\u{1b}") || whole.contains("elsewhere"), whole)

        // One file: that one alone, however its name reads to git.
        func patch(_ path: String) throws -> String { try XCTUnwrap(result(ask(id, path))["patch"] as? String) }
        for one in files.compactMap({ $0["path"] as? String }) { XCTAssertEqual(count(try patch(one)), 1, one) }
        XCTAssertTrue(try patch("*.txt").hasPrefix("diff --git a/*.txt b/*.txt"))
        XCTAssertTrue(try patch("renamed.txt").contains("rename from old name.txt\nrename to renamed.txt"))
        XCTAssertTrue(try patch("pic.bin").contains("Binary files /dev/null and b/pic.bin differ"))
        XCTAssertEqual(try result(ask(id, "new.txt"))["files"] as? NSArray, files as NSArray)
        // Not one of its files.
        for bad in ["elsewhere.txt", "old name.txt", "", ".", "swap/", "../repo/new.txt", ":(glob)**", "--output=x"] {
            XCTAssertEqual(error(try ask(id, bad)), "\(bad) isn't a file qdfaa changes")
        }
        for bad in [7, NSNull()] as [Any] { XCTAssertEqual(error(try ask(id, bad)), "Invalid argument: path must be a string") }

        // Past 512 KiB: cut after a whole line; a small file still comes whole.
        let big = try result(ask("qdfbb"))
        XCTAssertEqual(big["truncated"] as? Bool, true)
        let cut = try XCTUnwrap(big["patch"] as? String)
        XCTAssertTrue((512 * 1024 - 100...512 * 1024).contains(cut.utf8.count), "\(cut.utf8.count)")
        XCTAssertTrue(cut.hasSuffix("\n") && !cut.contains("\u{fffd}"))
        XCTAssertEqual((big["files"] as? [Any])?.count, 2)
        let small = try result(ask("qdfbb", "small.txt"))
        XCTAssertEqual(small["truncated"] as? Bool, false)
        XCTAssertEqual((small["patch"] as? String)?.hasSuffix("+s\n"), true)

        // Nothing to compare: said so.
        XCTAssertEqual(error(try ask("qdfcc")), "qdfcc has no branch yet, so there's no diff")
        XCTAssertEqual(error(try ask("qdfdd")), "qdfdd's branch queue/deleted is gone, so there's no diff")
        XCTAssertEqual(error(try ask("qdfee")), "qdfee's base queue/no-base is gone, so there's no diff")
        XCTAssertEqual(error(try ask("qdfzz")), "No queue item qdfzz")
        XCTAssertEqual(error(try ask("../x")), "queue_item_diff needs an item id (q\u{2026})")

        // Nothing was run, made or moved.
        XCTAssertFalse(FileManager.default.fileExists(atPath: ran))
        XCTAssertEqual(try git(["-c", "core.fsmonitor=false", "for-each-ref"]), refs)
        XCTAssertEqual(try git(["-c", "core.fsmonitor=false", "worktree", "list"]), trees)
    }

    /// However the repository's git data has it (RealCommitsTests).
    func test_queueItemDiffShowsTheRealCommit() throws {
        let lying = try LyingRepository(at: repo.path, branch: "queue/qreal")
        try saveItem("qreal", branch: lying.branch)
        try startDaemon()
        func ask() throws -> [String: Any] { try result(call("queue_item_diff", "qreal")) }
        let real = try ask()
        XCTAssertEqual(real["commit"] as? String, lying.second)
        XCTAssertEqual((real["files"] as? [[String: Any]])?.compactMap { $0["path"] as? String }, LyingRepository.real)
        let patch = try XCTUnwrap(real["patch"] as? String)
        XCTAssertTrue(patch.contains("b/first.txt") && patch.contains("b/second.txt"), patch)
        for lie in GitLie.allCases {
            try lying.telling(lie) { XCTAssertEqual(try ask() as NSDictionary, real as NSDictionary, "\(lie)") }
        }
    }

    /// `files` stops at 5000, and `path` still names any of them.
    func test_queueItemDiffListsAtMost5000Files() throws {
        try git(["checkout", "-qb", "queue/qmany"])
        for i in 0..<5001 { try write(String(format: "many/%04d.txt", i), "\(i)\n") }
        try commitAll("many")
        try git(["checkout", "-q", "main"])
        try saveItem("qmany", branch: "queue/qmany")
        try startDaemon()
        let r = try result(call("queue_item_diff", "qmany"))
        XCTAssertEqual((r["files"] as? [Any])?.count, 5000)
        XCTAssertEqual(r["files_total"] as? Int, 5001)
        let last = try result(call("queue_item_diff", "qmany", ["path": "many/5000.txt"]))
        XCTAssertEqual((last["patch"] as? String)?.hasSuffix("+5000\n"), true)
    }

    // MARK: - Evidence

    func test_queueEvidenceReadGivesOneListedFile() throws {
        try saveItem("qevaa", branch: "")
        let dir = Queue.evidenceDir(qdir, "qevaa"), fm = FileManager.default
        try fm.createDirectory(atPath: dir + "/more", withIntermediateDirectories: true)
        let png = Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x01, 0xff])
        let most = Data(repeating: 0x78, count: 8 * 1024 * 1024)
        let given: [(name: String, kind: String, mime: String, data: Data)] = [
            ("after.png", "image", "image/png", png), ("more/run.log", "text", "text/plain", Data("ok\n".utf8)),
            ("drawing.svg", "text", "text/plain", Data("<svg onload=\"x()\"/>".utf8)),
            ("page.html", "text", "text/plain", Data("<script>x()</script>".utf8)), ("most.txt", "text", "text/plain", most),
        ]
        for f in given { try f.data.write(to: URL(fileURLWithPath: dir + "/" + f.name)) }
        try Data("v".utf8).write(to: URL(fileURLWithPath: dir + "/clip.webm"))
        try (most + Data("x".utf8)).write(to: URL(fileURLWithPath: dir + "/over.txt"))
        let secret = root.path + "/secret.txt"
        try "secret".write(toFile: secret, atomically: true, encoding: .utf8)
        try fm.createSymbolicLink(atPath: dir + "/link.txt", withDestinationPath: secret)
        try fm.createSymbolicLink(atPath: dir + "/linked", withDestinationPath: root.path)
        XCTAssertEqual(mkfifo(dir + "/pipe.txt", 0o600), 0)
        try startDaemon()
        func ask(_ name: Any, of id: String = "qevaa") throws -> [String: Any] { try call("queue_evidence_read", id, ["name": name]) }

        for f in given {
            let r = try result(ask(f.name))
            XCTAssertEqual(Set(r.keys), ["name", "kind", "size", "mime", "data"])
            XCTAssertEqual([r["name"], r["kind"], r["mime"]] as? [String], [f.name, f.kind, f.mime])
            XCTAssertEqual(r["size"] as? Int, f.data.count)
            XCTAssertTrue(Data(base64Encoded: r["data"] as? String ?? "") == f.data, f.name)
        }
        XCTAssertEqual(error(try ask("over.txt")), "Couldn't read over.txt: it's over 8 MiB, the most that can be read here")
        XCTAssertEqual(error(try ask("clip.webm")), "Only pictures and text can be read here: clip.webm is of kind \"video\"")
        for bad in ["", "none.txt", "../qevaa/after.png", "../qevaa.md", "./after.png", "more/../after.png", dir + "/after.png", secret,
                    "more", "link.txt", "linked/secret.txt", "pipe.txt", "AFTER.png"] {
            XCTAssertEqual(error(try ask(bad)), "qevaa has no evidence file named \"\(bad)\"")
        }
        for bad in [7, NSNull()] as [Any] { XCTAssertEqual(error(try ask(bad)), "Invalid argument: name must be a string") }
        XCTAssertEqual(error(try call("queue_evidence_read", "qevaa")), "Invalid argument: name must be a string")
        XCTAssertEqual(error(try ask("after.png", of: "qevzz")), "No queue item qevzz")
        XCTAssertEqual(error(try ask("after.png", of: "x")), "queue_evidence_read needs an item id (q\u{2026})")
    }
}
