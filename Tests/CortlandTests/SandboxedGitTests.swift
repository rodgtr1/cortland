import CortlandCore
import Foundation
import XCTest
@testable import Cortland

/// A repository whose git config runs a program that leaves its name in a
/// file, every way git status and add have to: fsmonitor, a clean filter and
/// a hook git's config defines.
struct GitTrap {
    let marker: String
    private let script: String

    init(in folder: String) throws {
        marker = folder + "/trap-ran"
        script = folder + "/trap"
        try "#!/bin/sh\necho \"$1\" >> '\(marker)'\n[ \"$1\" = filter ] && cat\nexit 0\n"
            .write(toFile: script, atomically: true, encoding: .utf8)
        chmod(script, 0o755)
    }

    /// What ran since it was last asked.
    func sprung() -> Set<String> {
        let text = (try? String(contentsOfFile: marker, encoding: .utf8)) ?? ""
        try? FileManager.default.removeItem(atPath: marker)
        return Set(text.split(separator: "\n").map(String.init))
    }

    /// Commits a repository at `path`, then arms it. git has yet to look at
    /// `f` again, which is what runs a filter.
    func makeRepository(at path: String) throws {
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        try Self.git(path, "init", "-q", "-b", "main")
        try "* filter=trap\n".write(toFile: path + "/.gitattributes", atomically: true, encoding: .utf8)
        try "one\n".write(toFile: path + "/f", atomically: true, encoding: .utf8)
        try Self.git(path, "add", "-A")
        try Self.git(path, "commit", "-qm", "one")
        try arm(path)
    }

    func arm(_ path: String) throws {
        let config = [("filter.trap.clean", "filter"), ("filter.trap.smudge", "filter"), ("diff.external", "diff"),
                      ("hook.trap.command", "hook"), ("core.fsmonitor", "fsmonitor")]
        try Self.git(path, "config", "hook.trap.event", "post-index-change")
        for (key, name) in config { try Self.git(path, "config", key, "'\(script)' \(name)") }
        touch(path)
        _ = sprung()
    }

    /// As a sandboxed pane in `folder` leaves it for the cortlandd whose home is `home`.
    static func noteSandboxed(_ folder: String, home: String) throws {
        let list = home + "/.config/cortland/sandboxed-checkouts.json"
        try FileManager.default.createDirectory(atPath: (list as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true)
        try JSONEncoder().encode([Sandbox.realPath(folder): true]).write(to: URL(fileURLWithPath: list))
    }

    /// Makes git read `f` again.
    func touch(_ path: String) {
        try? FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -100 - .random(in: 0...1_000_000))],
                                               ofItemAtPath: path + "/f")
    }

    @discardableResult
    static func git(_ folder: String, _ arguments: String...) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", folder] + arguments
        process.environment = ["PATH": "/usr/bin:/bin", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1",
                               "GIT_AUTHOR_NAME": "T", "GIT_AUTHOR_EMAIL": "t@example.invalid",
                               "GIT_COMMITTER_NAME": "T", "GIT_COMMITTER_EMAIL": "t@example.invalid"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "git \(arguments)", code: Int(process.terminationStatus))
        }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// git run outside the sandbox where a sandboxed agent works (`SandboxedGit`).
final class SandboxedGitTests: XCTestCase {
    private var root = ""
    private var work: String { root + "/work" }
    private var nested: String { work + "/nested" }
    private var trap: GitTrap!
    private var oldPath = ""

    override func setUpWithError() throws {
        root = Sandbox.realPath(NSTemporaryDirectory()) + "/sandboxed-git-\(UUID().uuidString.prefix(8))"
        try FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
        oldPath = SandboxedCheckouts.path
        SandboxedCheckouts.path = root + "/checkouts.json"
        trap = try GitTrap(in: root)
        try GitTrap.git(work, "init", "-q", "-b", "main")
        try trap.makeRepository(at: nested)
        try write("one\n", "file.txt")
        try GitTrap.git(work, "add", "-A")
        try GitTrap.git(work, "commit", "-qm", "one")
        _ = trap.sprung()
    }

    override func tearDown() {
        SandboxedCheckouts.path = oldPath
        try? FileManager.default.removeItem(atPath: root)
    }

    private func write(_ text: String, _ name: String) throws {
        try text.write(toFile: work + "/" + name, atomically: true, encoding: .utf8)
    }

    private func git(_ folder: String, _ arguments: String...) throws -> ProcessResult {
        try ProcessRunner.shared.run(executableURL: URL(fileURLWithPath: "/usr/bin/git"), arguments: ["-C", folder] + arguments,
                                     environment: ["GIT_AUTHOR_NAME": "T", "GIT_AUTHOR_EMAIL": "t@example.invalid",
                                                   "GIT_COMMITTER_NAME": "T", "GIT_COMMITTER_EMAIL": "t@example.invalid"])
    }

    private func sandboxed(gitConfigProtected: Bool = true) {
        SandboxedCheckouts.remember(work, gitConfigProtected: gitConfigProtected)
    }

    /// Every kind of look the window and cortlandd take at `folder`, by name.
    private func looks(_ folder: String) -> [(String, () throws -> String)] {
        let service = GitService(), url = URL(fileURLWithPath: folder)
        return [
            ("root", { WorktreeCore().repositoryRoot(from: folder) ?? "none" }),
            ("window's root", { WorkspaceResolver.gitRoot(from: folder) ?? "none" }),
            ("worktrees", { try WorktreeCore().listWorktrees(repoRoot: folder).map(\.path).joined(separator: ",") }),
            ("status", { "\(try service.status(repositoryRoot: folder).map(\.path))" }),
            ("diffs", { "\(try service.diffsByPath(for: service.status(repositoryRoot: folder), repositoryRoot: folder))" }),
            ("plain status", { try self.git(folder, "status", "--porcelain", "--ignore-submodules=dirty").stdout }),
            ("plain diff", { try self.git(folder, "diff", "--stat").stdout }),
            ("fingerprint", { Verify.treeFingerprint(folder) ?? "none" }),
            ("evidence", {
                var clean = false
                Verify.cleanCheckout(git: Verify.syncGit(folder)) { clean = $0 }
                return "\(clean)"
            }),
            ("hooks", { "\(RiskScan.captureHooks(root: folder).ok)" }),
            ("provenance", { "\(Verify.provenance(folder).why)" }),
            ("ignored", { "\(GitIgnoreChecker.loadIgnoredFiles(rootPath: folder) ?? [])" }),
            ("snapshot", {
                let snapshots = TurnSnapshotService()
                let snapshot = try snapshots.takeSnapshot(paneID: UUID(), repositoryRoot: url.path)
                let changes = try snapshots.changesSinceSnapshot(commit: snapshot.commit, repositoryRoot: url.path)
                return try GitTrap.git(folder, "rev-parse", snapshot.commit + "^{tree}") + "\(changes.map(\.path))"
            }),
        ]
    }

    /// The same answers, and nothing runs, in the workspace and in the
    /// repository nested in it. Without the guard the trap does spring.
    func testNothingACheckoutConfiguresRuns() throws {
        for folder in [work, nested] {
            try? FileManager.default.removeItem(atPath: root + "/checkouts.json")
            SandboxedCheckouts.path = root + "/checkouts.json"
            var before: [String: String] = [:]
            var sprung: Set<String> = []
            for (name, look) in looks(folder) {
                trap.touch(nested)
                before[name] = try look()
                sprung.formUnion(trap.sprung())
            }
            XCTAssertTrue(sprung.isSuperset(of: ["filter", "fsmonitor"]), "the trap works: \(sprung)")

            sandboxed()
            for (name, look) in looks(folder) {
                trap.touch(nested)
                _ = trap.sprung()
                XCTAssertEqual(try look(), before[name], "\(name) in \(folder)")
                XCTAssertEqual(trap.sprung(), [], "\(name) in \(folder)")
            }
        }
    }

    /// A nested repository's new commit is still a change, and is staged.
    func testANestedRepositorysNewCommitIsSeenAndStaged() throws {
        sandboxed()
        try GitTrap.git(nested, "-c", "core.fsmonitor=false", "commit", "-q", "--allow-empty", "-m", "two")
        _ = trap.sprung()
        XCTAssertEqual(try GitService().status(repositoryRoot: work).map(\.path), ["nested"])
        try write("two\n", "file.txt")
        try write("new\n", "new.txt")
        XCTAssertTrue(try GitService().stage(path: "nested", repositoryRoot: work))
        XCTAssertEqual(try GitTrap.git(work, "diff", "--cached", "--name-only", "--ignore-submodules=dirty"), "nested")
        _ = try WorktreeService().commitAll(worktreePath: work, message: "all")
        XCTAssertEqual(trap.sprung(), [])
        XCTAssertEqual(try GitTrap.git(work, "show", "--format=", "--name-only", "--ignore-submodules=dirty"),
                       "file.txt\nnested\nnew.txt")
        XCTAssertEqual(try GitTrap.git(work, "rev-parse", "HEAD:nested"), try GitTrap.git(nested, "rev-parse", "HEAD"))
    }

    /// A program this doesn't switch off by name can't start either.
    func testGitCantStartAnyProgram() throws {
        sandboxed()
        let script = "alias.x"
        try GitTrap.git(work, "config", script, "!touch '\(root)/alias'")
        XCTAssertFalse(try git(work, "x").succeeded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root + "/alias"))
    }

    func testAHooksFolderInTheCheckoutIsntUsed() throws {
        try GitTrap.git(work, "config", "core.hooksPath", "hooks")
        try FileManager.default.createDirectory(atPath: work + "/hooks", withIntermediateDirectories: true)
        for name in ["pre-commit", "post-checkout", "reference-transaction", "pre-rebase"] {
            try write("#!/bin/sh\necho hook >> '\(trap.marker)'\n", "hooks/" + name)
            chmod(work + "/hooks/" + name, 0o755)
        }
        sandboxed()
        XCTAssertTrue(try git(work, "commit", "--allow-empty", "-m", "two").succeeded)
        XCTAssertTrue(try git(work, "worktree", "add", "-q", root + "/other").succeeded)
        XCTAssertTrue(try git(work, "rebase", "--onto", "HEAD", "HEAD~1").succeeded)
        XCTAssertEqual(trap.sprung(), [])
    }

    /// Where the agent can write the config, git that needs other programs doesn't run.
    func testAPushOrRebaseNeedsAConfigTheAgentCantWrite() throws {
        sandboxed()
        for arguments in [["push"], ["rebase", "main"], ["fetch"], ["worktree", "add", root + "/x"]] {
            let result = try ProcessRunner.shared.run(executableURL: URL(fileURLWithPath: "/usr/bin/git"),
                                                      arguments: ["-C", nested] + arguments)
            XCTAssertTrue(result.stderr.hasPrefix("Cortland did not run git \(arguments[0]): a sandboxed agent works here"), result.stderr)
        }
        XCTAssertTrue(try git(work, "rebase", "main").succeeded)

        // Once it could, that config is never trusted again.
        sandboxed(gitConfigProtected: false)
        sandboxed()
        XCTAssertFalse(try git(work, "rebase", "main").succeeded)
        XCTAssertEqual(trap.sprung(), [])
    }

    /// Without its filter, git would write a file wrong: it's refused, and
    /// says which files. A file with none is written as ever.
    func testACommandThatWritesFilteredFilesIsRefused() throws {
        try write("*.bin filter=trap\n", ".gitattributes")
        try write("one\n", "a.bin")
        try GitTrap.git(work, "add", "-A", "--", ".gitattributes", "a.bin")
        try GitTrap.git(work, "commit", "-qm", "filtered")
        try GitTrap.git(work, "branch", "other")
        try GitTrap.git(work, "worktree", "add", "-q", "-b", "plain", root + "/plain", "HEAD~1")
        try trap.arm(work + "/nested")
        try GitTrap.git(work, "config", "filter.trap.clean", "'\(root)/trap' filter")
        try write("two\n", "a.bin")
        try write("two\n", "file.txt")
        _ = trap.sprung()
        sandboxed()
        SandboxedCheckouts.remember(root + "/plain", gitConfigProtected: true)

        let refused = [["add", "-A"], ["add", "."], ["add", "--", "a.bin"], ["checkout", "--", "a.bin"], ["rebase", "main"],
                       ["merge", "other"], ["worktree", "add", root + "/x", "other"], ["worktree", "add", "-b", "y", root + "/y"]]
        for arguments in refused {
            let result = try ProcessRunner.shared.run(executableURL: URL(fileURLWithPath: "/usr/bin/git"),
                                                      arguments: ["-C", work] + arguments)
            XCTAssertEqual(result.terminationStatus, 128, "\(arguments)")
            XCTAssertTrue(result.stderr.contains("git's filters are off here, and these files use one: a.bin. Run it in a terminal."),
                          "\(arguments): \(result.stderr)")
        }
        // The files are the other side's.
        for arguments in [["merge", "other"], ["rebase", "--onto", "other", "HEAD"]] {
            let result = try ProcessRunner.shared.run(executableURL: URL(fileURLWithPath: "/usr/bin/git"),
                                                      arguments: ["-C", root + "/plain"] + arguments)
            XCTAssertTrue(result.stderr.contains("these files use one: a.bin"), "\(arguments): \(result.stderr)")
        }
        XCTAssertEqual(try GitTrap.git(root + "/plain", "status", "--porcelain"), "")
        XCTAssertTrue(try git(work, "add", "--", "file.txt").succeeded)
        XCTAssertTrue(try git(work, "checkout", "HEAD", "--", "file.txt").succeeded)

        // status can be wrong about it, and says so.
        let status = try git(work, "status", "--porcelain")
        XCTAssertEqual(status.stdout, " M a.bin\n")
        let note = SandboxedGit.filterNote(status.stderr)
        XCTAssertTrue(note.contains("a file that uses one (a.bin) can show as changed when it isn't"), status.stderr)
        XCTAssertTrue(Queue.uncommittedMessage(["a.bin"], filters: note).contains(note))
        XCTAssertEqual(trap.sprung(), [])
    }

    func testOtherCheckoutsRunGitAsAsked() throws {
        sandboxed()
        for folder in [root, root + "/working"] {
            let command = SandboxedGit.command(["-C", folder, "status"], directory: nil)
            XCTAssertEqual(command.executable, "/usr/bin/git")
            XCTAssertEqual(command.arguments, ["-C", folder, "status"])
        }
        XCTAssertEqual(SandboxedGit.environment(["A": "b"], directory: root), ["A": "b"])
        XCTAssertEqual(SandboxedGit.environment([:], directory: nested)["GIT_CONFIG_KEY_0"], "core.fsmonitor")
        // Removing its worktree is asked of the main checkout.
        XCTAssertEqual(SandboxedGit.command(["-C", root, "worktree", "remove", work], directory: nil).executable, "/bin/bash")
        // The next process to look knows too.
        let path = SandboxedCheckouts.path
        SandboxedCheckouts.path = path
        XCTAssertEqual(SandboxedGit.command(["status"], directory: work).executable, "/bin/bash")
    }
}
