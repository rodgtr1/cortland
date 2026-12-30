import CortlandCore
import CortlandDaemonProtocol
import Darwin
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
        let folder = Sandbox.realPath(folder)
        try JSONEncoder().encode([folder: [folder: true, folder + "/.git/config": false]]).write(to: URL(fileURLWithPath: list))
    }

    /// Adds a worktree of `repository` at `path`, on a branch of its name,
    /// with a filter only its own config has. git has yet to look at `f` again.
    func makeWorktree(of repository: String, at path: String) throws {
        try Self.git(repository, "config", "extensions.worktreeConfig", "true")
        try Self.git(repository, "worktree", "add", "-q", "-b", (path as NSString).lastPathComponent, path)
        try "one\n".write(toFile: path + "/f", atomically: true, encoding: .utf8)
        try "f filter=trap\n".write(toFile: path + "/.gitattributes", atomically: true, encoding: .utf8)
        try Self.git(path, "add", "-A")
        try Self.git(path, "commit", "-qm", "f")
        try Self.git(path, "config", "--worktree", "filter.trap.clean", "'\(script)' filter")
        touch(path)
        _ = sprung()
    }

    /// Makes git read `f` again.
    func touch(_ path: String) {
        try? FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -100 - .random(in: 0...1_000_000))],
                                               ofItemAtPath: path + "/f")
    }

    /// `dated`: the committer's date.
    @discardableResult
    static func git(_ folder: String, dated: String? = nil, _ arguments: String...) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", folder] + arguments
        process.environment = ["PATH": "/usr/bin:/bin", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1",
                               "GIT_AUTHOR_NAME": "T", "GIT_AUTHOR_EMAIL": "t@example.invalid",
                               "GIT_COMMITTER_NAME": "T", "GIT_COMMITTER_EMAIL": "t@example.invalid"]
            .merging(dated.map { ["GIT_COMMITTER_DATE": $0] } ?? [:]) { $1 }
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

    /// As a sandboxed pane in `folder` (the workspace) leaves it.
    private func sandboxed(_ folder: String? = nil, gitConfigProtected: Bool = true) throws {
        let folder = folder ?? work
        let config = ["config", "config.worktree"].map { Sandbox.Rule(path: folder + "/.git/" + $0, mode: .readOnly) }
        try SandboxedCheckouts.remember(folder, rules: [Sandbox.Rule(path: "/", mode: .readOnly), Sandbox.Rule(path: folder, mode: .readWrite)]
            + (gitConfigProtected ? config : []))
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

            try sandboxed()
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
        try sandboxed()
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
        try sandboxed()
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
        try sandboxed()
        XCTAssertTrue(try git(work, "commit", "--allow-empty", "-m", "two").succeeded)
        XCTAssertTrue(try git(work, "worktree", "add", "-q", root + "/other").succeeded)
        XCTAssertTrue(try git(work, "rebase", "--onto", "HEAD", "HEAD~1").succeeded)
        XCTAssertEqual(trap.sprung(), [])
    }

    /// Where the agent can write the config, git that needs other programs doesn't run.
    func testAPushOrRebaseNeedsAConfigTheAgentCantWrite() throws {
        try sandboxed()
        for arguments in [["push"], ["rebase", "main"], ["fetch"], ["worktree", "add", root + "/x"]] {
            let result = try ProcessRunner.shared.run(executableURL: URL(fileURLWithPath: "/usr/bin/git"),
                                                      arguments: ["-C", nested] + arguments)
            XCTAssertTrue(result.stderr.hasPrefix("Cortland did not run git \(arguments[0]): a sandboxed agent works here"), result.stderr)
        }
        XCTAssertTrue(try git(work, "rebase", "main").succeeded)

        // Once it could, that config is never trusted again.
        try sandboxed(gitConfigProtected: false)
        try sandboxed()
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
        try sandboxed()
        try sandboxed(root + "/plain")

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

    /// Commits in `folder`, signed as git's config says, and pushes: what the config ran.
    private func whatSigningAndPushingRun(_ folder: String) throws -> (ran: Set<String>, commit: ProcessResult, push: ProcessResult) {
        _ = trap.sprung()
        let commit = try git(folder, "commit", "--allow-empty", "-m", "signed")
        let push = try git(folder, "push", "ssh://nowhere.invalid/x", "HEAD")
        return (trap.sprung(), commit, push)
    }

    /// The workspace's config is protected, but includes a file the agent can
    /// write, or make: directly, on a condition, through another, or a link.
    func testAProtectedConfigThatIncludesAFileOfTheAgentsRunsNothing() throws {
        let theirs = "[commit]\n\tgpgsign = true\n[gpg]\n\tprogram = \(root)/sign\n[core]\n\tsshCommand = \(root)/ssh\n"
        for name in ["sign", "ssh"] {
            try "#!/bin/sh\necho \(name) >> '\(trap.marker)'\nexit 1\n".write(toFile: root + "/" + name, atomically: true, encoding: .utf8)
            chmod(root + "/" + name, 0o755)
        }
        try write(theirs, "team.gitconfig")
        try "[include]\n\tpath = work/team.gitconfig\n".write(toFile: root + "/between", atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: root + "/link", withDestinationPath: work + "/team.gitconfig")
        let includes = [("include.path", "../team.gitconfig"), ("include.path", root + "/between"), ("include.path", root + "/link"),
                        ("includeIf.onbranch:main.path", work + "/team.gitconfig")]
        for (key, value) in includes {
            SandboxedCheckouts.path = root + "/none.json"
            try GitTrap.git(work, "config", key, value)
            XCTAssertEqual(try whatSigningAndPushingRun(work).ran, ["sign", "ssh"], "with no sandbox, \(key) \(value)")

            SandboxedCheckouts.path = root + "/checkouts.json"
            try sandboxed()
            let (ran, commit, push) = try whatSigningAndPushingRun(work)
            XCTAssertEqual(ran, [], "\(key) \(value)")
            for (name, result) in [("commit", commit), ("push", push)] {
                XCTAssertTrue(result.stderr.hasPrefix("Cortland did not run git \(name): a sandboxed agent works here and can write "),
                              "\(key) \(value): \(result.stderr)")
                XCTAssertTrue(result.stderr.contains("team.gitconfig") || result.stderr.contains("/link"), result.stderr)
            }
            XCTAssertFalse(try git(work, "rebase", "main").succeeded)
            try GitTrap.git(work, "config", "--unset-all", key)
        }

        // Not there yet, or for another branch: the agent could change that once git runs.
        for (key, value) in [("include.path", "../later"), ("includeIf.onbranch:other.path", "../team.gitconfig")] {
            try GitTrap.git(work, "config", key, value)
            XCTAssertFalse(try git(work, "rebase", "main").succeeded, key)
            // Nothing signs this one, so it needs no program.
            XCTAssertTrue(try git(work, "commit", "--allow-empty", "-m", "unsigned").succeeded, key)
            try GitTrap.git(work, "config", "--unset-all", key)
        }

        // One no sandbox can write is the person's own: it's used.
        try theirs.write(toFile: root + "/mine", atomically: true, encoding: .utf8)
        try GitTrap.git(work, "config", "include.path", root + "/mine")
        XCTAssertEqual(try whatSigningAndPushingRun(work).ran, ["sign", "ssh"])
        // Until some sandbox could.
        try SandboxedCheckouts.remember(root + "/nowhere", rules: [Sandbox.Rule(path: root + "/mine", mode: .readWrite)])
        XCTAssertEqual(try whatSigningAndPushingRun(work).ran, [])
    }

    // MARK: - Programs a protected config names

    /// A web server that wants a login, for git to ask a credential helper.
    private func startServer() throws -> (Process, String) {
        let script = """
        import http.server
        class H(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                self.send_response(401); self.send_header("WWW-Authenticate", "Basic realm=x")
                self.send_header("Content-Length", "0"); self.end_headers()
            def log_message(self, *a): pass
        s = http.server.HTTPServer(("127.0.0.1", 0), H)
        print(s.server_port, flush=True)
        s.serve_forever()
        """
        let process = Process(), out = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-c", script]
        process.standardOutput = out
        try process.run()
        let port = String(decoding: out.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return (process, "http://127.0.0.1:\(port)/x")
    }

    private func makeProgram(_ path: String) throws {
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try "#!/bin/sh\necho ran >> '\(trap.marker)'\nexit 1\n".write(toFile: path, atomically: true, encoding: .utf8)
        chmod(path, 0o755)
    }

    /// The config is protected, and names a program the agent can write.
    func testAProgramASandboxCanWriteIsNeverRun() throws {
        let (server, url) = try startServer()
        defer { server.terminate() }
        let tool = work + "/tools/tool", shared = root + "/shared/tool"
        try makeProgram(tool)
        try makeProgram(shared)
        try makeProgram(root + "/shared/bin/ssh")
        try FileManager.default.createSymbolicLink(atPath: root + "/link", withDestinationPath: tool)

        let commit = ["commit", "--allow-empty", "-m", "x"], ssh = ["push", "ssh://nowhere.invalid/x", "HEAD"], http = ["ls-remote", url]
        let sign = [("commit.gpgsign", "true")]
        // What's set, in the config or the environment; the command that runs it; the setting and path the refusal names.
        let cases: [(config: [(String, String)], env: [String: String], command: [String], names: String, path: String)] = [
            (sign + [("gpg.program", tool)], [:], commit, "gpg.program", tool),
            (sign + [("gpg.program", root + "/link")], [:], commit, "gpg.program", root + "/link"),
            (sign + [("gpg.program", shared)], [:], commit, "gpg.program", shared),
            (sign + [("gpg.format", "x509"), ("gpg.x509.program", tool)], [:], commit, "gpg.x509.program", tool),
            (sign + [("gpg.format", "ssh"), ("gpg.ssh.program", tool), ("user.signingkey", "key::ssh-ed25519 AAAA")], [:], commit, "gpg.ssh.program", tool),
            (sign + [("gpg.format", "ssh"), ("gpg.ssh.defaultKeyCommand", tool)], [:], commit, "gpg.ssh.defaultKeyCommand", tool),
            ([("core.sshCommand", tool)], [:], ssh, "core.sshCommand", tool),
            ([("core.sshCommand", "tools/tool -v")], [:], ssh, "core.sshCommand", tool),
            ([("core.sshCommand", "sh '\(tool)' -v")], [:], ssh, "core.sshCommand", tool),
            ([("core.sshCommand", "A=b exec \(shared)")], [:], ssh, "core.sshCommand", shared),
            ([], ["GIT_SSH_COMMAND": tool + " -v"], ssh, "GIT_SSH_COMMAND", tool),
            ([], ["GIT_SSH": tool], ssh, "GIT_SSH", tool),
            ([], ["PATH": root + "/shared/bin:/usr/bin:/bin"], ssh, "ssh, on PATH", root + "/shared/bin/ssh"),
            ([("credential.helper", tool)], [:], http, "credential.helper", tool),
            ([("credential.helper", "!\(tool) x")], [:], http, "credential.helper", tool),
            ([("credential.http://127.0.0.1.helper", ""), ("credential.http://127.0.0.1.useHttpPath", "false"),
              ("credential.helper", tool)], [:], http, "credential.helper", tool),
            ([], ["GIT_ASKPASS": tool], http, "GIT_ASKPASS", tool),
            ([("core.askPass", tool)], [:], http, "core.askPass", tool),
            ([("core.gitProxy", tool)], [:], ["ls-remote", "git://nowhere.invalid/x"], "core.gitProxy", tool),
            ([("protocol.ext.allow", "always"), ("remote.r.url", "ext::\(tool) %S")], [:], ["fetch", "r"], "remote.r.url", tool),
        ]
        for (at, test) in cases.enumerated() {
            for (key, value) in test.config { try GitTrap.git(work, "config", key, value) }
            // As cortlandd starts it: ProcessRunner has a GIT_ASKPASS of its own.
            func run() throws -> (ran: Set<String>, error: String) {
                _ = trap.sprung()
                var env = ["GIT_AUTHOR_NAME": "T", "GIT_AUTHOR_EMAIL": "t@example.invalid", "GIT_COMMITTER_NAME": "T",
                           "GIT_COMMITTER_EMAIL": "t@example.invalid", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_TERMINAL_PROMPT": "0",
                           "PATH": "/usr/bin:/bin", "HOME": root, "TMPDIR": root]
                env.merge(test.env) { $1 }
                let command = SandboxedGit.command(["-C", work] + test.command, directory: nil), process = Process(), error = Pipe()
                process.executableURL = URL(fileURLWithPath: command.executable)
                process.arguments = command.arguments
                process.environment = env
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = FileHandle.nullDevice
                process.standardError = error
                try process.run()
                let said = error.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                return (trap.sprung(), String(decoding: said, as: UTF8.self))
            }
            let what = "\(at): \(test.names) \(test.config) \(test.env)"
            SandboxedCheckouts.path = root + "/none.json"
            let plain = try run()
            XCTAssertEqual(plain.ran, ["ran"], "with no sandbox, \(what): \(plain.error)")
            SandboxedCheckouts.path = root + "/checkouts.json"
            try sandboxed()
            try SandboxedCheckouts.remember(root + "/shared", rules: [])
            let (ran, error) = try run()
            XCTAssertEqual(ran, [], what)
            XCTAssertEqual(error, "Cortland did not run git \(test.command[0]): git here would run \(test.path) (\(test.names)), "
                + "and a sandboxed agent can write there. Run it in a terminal.\n", what)
            for key in Set(test.config.map(\.0)) { try GitTrap.git(work, "config", "--unset-all", key) }
        }
    }

    /// Commit and Push in the window.
    @MainActor
    func testTheWindowsCommitAndPushRunNoProgramOfTheAgents() throws {
        let tool = work + "/tools/tool"
        try makeProgram(tool)
        try GitTrap.git(work, "remote", "add", "origin", "ssh://nowhere.invalid/x")
        try GitTrap.git(work, "config", "push.default", "current")
        for (key, value) in [("commit.gpgsign", "true"), ("gpg.program", tool), ("core.sshCommand", tool),
                             ("user.name", "T"), ("user.email", "t@example.invalid")] {
            try GitTrap.git(work, "config", key, value)
        }
        for guarded in [false, true] {
            SandboxedCheckouts.path = root + "/\(guarded).json"
            if guarded { try sandboxed() }
            try write("\(guarded)\n", "file.txt")
            try GitTrap.git(work, "add", "file.txt")
            _ = trap.sprung()
            let model = GitStatusModel()
            model.showRepository(work)
            func wait(_ start: (@escaping @MainActor (Bool, String?) -> Void) -> Void) throws -> String {
                var outcome: (Bool, String?)?
                start { outcome = ($0, $1) }
                let end = Date() + 20
                while outcome == nil, Date() < end { RunLoop.main.run(until: Date() + 0.02) }
                let (ok, why) = try XCTUnwrap(outcome)
                XCTAssertFalse(ok)
                return why ?? ""
            }
            for (name, setting) in [("commit", "gpg.program"), ("push", "gpg.program")] {
                let why = try wait { done in name == "commit" ? model.commit(message: "x", completion: done) : model.push(completion: done) }
                XCTAssertEqual(trap.sprung(), guarded ? [] : ["ran"], "\(name): \(why)")
                XCTAssertEqual(why.contains("git here would run \(tool) (\(setting))"), guarded, "\(name): \(why)")
            }
        }
    }

    /// These need more than a command to run them; they're refused by name.
    func testOtherSettingsThatNameAProgramAreRefused() throws {
        let tool = work + "/tool"
        try makeProgram(tool)
        try sandboxed()
        for key in ["core.alternateRefsCommand", "uploadpack.packObjectsHook", "gc.recentObjectsHook", "remote.r.receivepack"] {
            try GitTrap.git(work, "config", key, tool)
            let result = try git(work, "rebase", "main")
            XCTAssertTrue(result.stderr.contains("git here would run \(tool) (\(key))"), "\(key): \(result.stderr)")
            // Nothing signs a commit: it starts no program.
            XCTAssertTrue(try git(work, "commit", "--allow-empty", "-m", "x").succeeded, key)
            try GitTrap.git(work, "config", "--unset", key)
        }
        // It can't be told what this runs.
        try GitTrap.git(work, "config", "credential.helper", "!f() { echo password=$TOKEN; }; f")
        let result = try git(work, "rebase", "main")
        XCTAssertTrue(result.stderr.contains("credential.helper is a shell command with variables in it"), result.stderr)
        XCTAssertEqual(trap.sprung(), [])
    }

    /// The person's own, wherever a sandbox can't write, still run.
    func testProgramsNoSandboxCanWriteStillRun() throws {
        let mine = root + "/bin/mine"
        try makeProgram(mine)
        try makeProgram(root + "/bin/ssh")
        try makeProgram(root + "/planted/ssh")
        try sandboxed()
        try SandboxedCheckouts.remember(root + "/planted", rules: [])
        for (key, value) in [("core.sshCommand", mine), ("core.sshCommand", "A=b \(mine) -o BatchMode=yes"), ("core.sshCommand", "sh -c '\(mine)'")] {
            try GitTrap.git(work, "config", key, value)
            XCTAssertEqual(try whatSigningAndPushingRun(work).ran, ["ran"], value)
            try GitTrap.git(work, "config", "--unset", key)
        }
        for value in ["osxkeychain", "!gh auth git-credential", "store --file \(root)/x", "!$HOME/none x"] {
            try GitTrap.git(work, "config", "credential.helper", value)
            let result = try git(work, "rebase", "main")
            XCTAssertTrue(result.succeeded, "\(value): \(result.stderr)")
        }
        // An earlier helper that a later, empty one drops isn't used.
        try GitTrap.git(work, "config", "credential.helper", work + "/dropped")
        try GitTrap.git(work, "config", "--add", "credential.helper", "")
        XCTAssertTrue(try git(work, "rebase", "main").succeeded)

        // The first ssh on PATH is the person's: one an agent has further on changes nothing.
        let result = try ProcessRunner.shared.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/git"), arguments: ["-C", work, "push", "ssh://nowhere.invalid/x", "HEAD"],
            environment: ["PATH": "\(root)/bin:\(root)/planted:/usr/bin:/bin"])
        XCTAssertFalse(result.stderr.contains("Cortland did not run"), result.stderr)
        XCTAssertEqual(trap.sprung(), ["ran"])
    }

    /// A push to a repository on this Mac runs the hooks it has.
    func testAPushToARepositoryASandboxCanWriteRunsNoHook() throws {
        for name in ["theirs", "mine"] {
            let remote = root + "/" + name + ".git"
            try GitTrap.git(root, "init", "-q", "--bare", remote)
            try "#!/bin/sh\necho ran >> '\(trap.marker)'\n".write(toFile: remote + "/hooks/post-receive", atomically: true, encoding: .utf8)
            chmod(remote + "/hooks/post-receive", 0o755)
            try GitTrap.git(work, "remote", "add", name, name == "mine" ? "file://" + remote : remote)
        }
        XCTAssertTrue(try git(work, "push", "theirs", "HEAD:refs/heads/a").succeeded)
        XCTAssertEqual(trap.sprung(), ["ran"])

        try sandboxed()
        try SandboxedCheckouts.remember(root + "/theirs.git", rules: [])
        for push in [["push", "theirs", "HEAD:refs/heads/b"], ["push", "-u", "theirs", "HEAD:refs/heads/b"]] {
            let result = try ProcessRunner.shared.run(executableURL: URL(fileURLWithPath: "/usr/bin/git"), arguments: ["-C", work] + push)
            XCTAssertTrue(result.stderr.contains("the hooks of the repository at \(root)/theirs.git (remote.theirs.url)"), result.stderr)
        }
        XCTAssertEqual(trap.sprung(), [])
        XCTAssertTrue(try git(work, "fetch", "theirs").succeeded)
        XCTAssertEqual(trap.sprung(), [])
        XCTAssertTrue(try git(work, "push", "mine", "HEAD:refs/heads/a").succeeded)
        XCTAssertEqual(trap.sprung(), ["ran"], "the person's own")
        // With no remote named, it's the branch's.
        try GitTrap.git(work, "config", "branch.main.remote", "theirs")
        XCTAssertTrue(try git(work, "push").stderr.contains("remote.theirs.url"))
        XCTAssertEqual(trap.sprung(), [])
    }

    /// Asked from a folder inside, and in a linked worktree, whose config is elsewhere.
    func testTheConfigIsFoundFromAnywhereInACheckout() throws {
        try FileManager.default.createDirectory(atPath: work + "/a/b", withIntermediateDirectories: true)
        try GitTrap.git(work, "worktree", "add", "-q", "-b", "linked", root + "/linked")
        // By the rules panes really get.
        for folder in [work, root + "/linked"] {
            let sandbox = Sandbox(Sandbox.Options(workspaceRoot: folder, controlSocketPath: "", daemonSocketPath: ""))
            try SandboxedCheckouts.remember(folder, rules: sandbox.describe())
        }
        for folder in [work + "/a/b", root + "/linked"] {
            let result = try git(folder, "rebase", "HEAD")
            XCTAssertTrue(result.succeeded, "\(folder): \(result.stderr)")
        }
        try write("", "team.gitconfig")
        try GitTrap.git(work, "config", "include.path", "../team.gitconfig")
        for folder in [work + "/a/b", root + "/linked"] {
            XCTAssertTrue(try git(folder, "rebase", "HEAD").stderr.contains("team.gitconfig"), folder)
        }
    }

    /// A checkout that can't be noted is an error, for its program not to
    /// start, and this process still takes care there.
    func testACheckoutThatCantBeNotedIsAnError() throws {
        let folder = root + "/readonly"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        SandboxedCheckouts.path = folder + "/checkouts.json"
        chmod(folder, 0o500)
        defer { chmod(folder, 0o700) }
        XCTAssertThrowsError(try sandboxed()) { XCTAssertTrue("\($0)".contains(folder + "/checkouts.json"), "\($0)") }
        XCTAssertTrue(SandboxedGit.guards(work))
        XCTAssertFalse(SandboxedGit.guards(root))
    }

    /// With a list that can't be read, any checkout may be a sandboxed one.
    func testAListThatCantBeReadGuardsEveryCheckout() throws {
        let list = SandboxedCheckouts.path
        for bad in ["not json", "{\"/a\": 3}"] {
            try bad.write(toFile: list, atomically: true, encoding: .utf8)
            SandboxedCheckouts.path = list
            trap.touch(nested)
            _ = trap.sprung()
            XCTAssertTrue(try git(work, "status", "--porcelain").succeeded)
            XCTAssertTrue(try git(nested, "status", "--porcelain").succeeded)
            XCTAssertEqual(trap.sprung(), [])
            let push = try git(work, "push")
            XCTAssertTrue(push.stderr.contains("it can't read \(list)"), push.stderr)
            XCTAssertThrowsError(try sandboxed())
            XCTAssertEqual(try String(contentsOfFile: list, encoding: .utf8), bad, "it's left as it was")
        }
    }

    // MARK: - Changes made in several steps

    /// Commits ten files, with a `z.bin` that uses a filter by `attributes`.
    private func makeFiltered(_ attributes: String) throws -> [String] {
        let names = (0..<10).map { "a\($0).txt" } + ["z.bin"]
        for name in names { try write("one\n", name) }
        try write(attributes, ".gitattributes")
        try GitTrap.git(work, "add", "--", ".gitattributes", "a0.txt", "a1.txt", "a2.txt", "a3.txt", "a4.txt", "a5.txt", "a6.txt",
                        "a7.txt", "a8.txt", "a9.txt", "z.bin")
        try GitTrap.git(work, "commit", "-qm", "files")
        try GitTrap.git(work, "config", "filter.trap.clean", "'\(root)/trap' filter")
        return names
    }

    private func contents() throws -> [String: String] {
        var out: [String: String] = [:]
        for name in try FileManager.default.subpathsOfDirectory(atPath: work) where !name.hasPrefix(".git/") && !name.hasPrefix("nested/") {
            out[name] = (try? String(contentsOfFile: work + "/" + name, encoding: .utf8)) ?? "folder"
        }
        return out
    }

    /// The filtered file is in the last batch, and a created one is in a
    /// restored one's way, which goes before the first.
    func testARewindThatWouldWriteAFilteredFileChangesNothing() throws {
        // The attributes that name the filter: here now, or only in the snapshot.
        for nowToo in [true, false] {
            let names = try makeFiltered("*.bin filter=trap\n")
            try sandboxed()
            let service = TurnSnapshotService(checkoutBatchSize: 3)
            let snapshot = try service.takeSnapshot(paneID: UUID(), repositoryRoot: work)
            for name in names { try write("two\n", name) }
            if !nowToo { try write("", ".gitattributes") }
            try FileManager.default.removeItem(atPath: work + "/a0.txt")
            try FileManager.default.createDirectory(atPath: work + "/a0.txt", withIntermediateDirectories: true)
            try write("made\n", "a0.txt/made")
            let before = try contents()

            XCTAssertThrowsError(try service.rewind(to: snapshot.commit, repositoryRoot: work)) {
                XCTAssertTrue("\($0.localizedDescription)".contains("these files use one: z.bin"), "\($0)")
            }
            XCTAssertEqual(try contents(), before)
            XCTAssertNil(try service.rewindUndoCommit(repositoryRoot: work))

            // With no sandbox it's restored, as before.
            SandboxedCheckouts.path = root + "/none.json"
            try service.rewind(to: snapshot.commit, repositoryRoot: work)
            XCTAssertEqual(try contents()["z.bin"], "one\n")
            XCTAssertEqual(try contents()["a0.txt"], "one\n")
            SandboxedCheckouts.path = root + "/checkouts.json"
            try GitTrap.git(work, "reset", "-q", "--hard", "HEAD~1")
        }
        _ = trap.sprung()
    }

    /// An undo is checked first as well, and keeps its ref to try again.
    func testAnUndoThatWouldWriteAFilteredFileChangesNothing() throws {
        _ = try makeFiltered("")
        try sandboxed()
        let service = TurnSnapshotService(checkoutBatchSize: 3)
        let snapshot = try service.takeSnapshot(paneID: UUID(), repositoryRoot: work)
        for name in ["a1.txt", "a2.txt", "a3.txt", "a4.txt", "z.bin"] { try write("two\n", name) }
        try service.rewind(to: snapshot.commit, repositoryRoot: work)
        XCTAssertEqual(try contents()["z.bin"], "one\n", "no file uses a filter: rewound")
        try write("*.bin filter=trap\n", ".gitattributes")
        let before = try contents()
        XCTAssertThrowsError(try service.undoRewind(repositoryRoot: work))
        XCTAssertEqual(try contents(), before)
        XCTAssertNotNil(try service.rewindUndoCommit(repositoryRoot: work))
        try write("", ".gitattributes")
        try service.undoRewind(repositoryRoot: work)
        XCTAssertEqual(try contents()["z.bin"], "two\n")
        XCTAssertEqual(trap.sprung(), [])
    }

    /// Discarding a rename removes the new file, then writes the old one.
    @MainActor
    func testADiscardedRenameOfAFilteredFileChangesNothing() throws {
        _ = try makeFiltered("*.bin filter=trap\n")
        try GitTrap.git(work, "mv", "z.bin", "moved.txt")
        let model = GitStatusModel()
        func discard() throws -> (ok: Bool, why: String?) {
            var outcome: (Bool, String?)?
            model.discard(path: "moved.txt", in: work) { outcome = ($0, $1) }
            let end = Date() + 20
            while outcome == nil, Date() < end { RunLoop.main.run(until: Date() + 0.02) }
            return try XCTUnwrap(outcome)
        }
        try sandboxed()
        let before = try contents()
        let refused = try discard()
        XCTAssertFalse(refused.ok)
        XCTAssertTrue(refused.why?.contains("these files use one: z.bin") == true, refused.why ?? "")
        XCTAssertEqual(try contents(), before)

        SandboxedCheckouts.path = root + "/none.json"
        XCTAssertTrue(try discard().ok)
        XCTAssertEqual(try contents()["z.bin"], "one\n")
        XCTAssertNil(try contents()["moved.txt"])
    }

    // MARK: - Removing a worktree, and nested repositories that are gone

    private func remove(_ branch: String, force: Bool = false) -> String {
        do {
            _ = try WorktreeCore().removeWorktree(forBranch: branch, directory: work, force: force)
            return ""
        } catch CortlandCore.WorktreeError.gitFailed(let why) {
            return why
        } catch { return "\(error)" }
    }

    /// Asked of the main checkout, which nothing sandboxed works in, it looks
    /// at the worktree by that one's config.
    func testRemovingAWorktreeRunsNothingItsOwnConfigNames() throws {
        for guarded in [false, true] {
            SandboxedCheckouts.path = root + "/\(guarded).json"
            let name = guarded ? "boxed" : "plain", path = root + "/" + name
            try trap.makeWorktree(of: work, at: path)
            XCTAssertNil(try? GitTrap.git(work, "config", "filter.trap.clean"), "only the worktree's config has it")
            if guarded { try sandboxed(path) }

            // Changed and untracked files keep it, and what's in them.
            for file in ["f", "new"] {
                try "two\n".write(toFile: path + "/" + file, atomically: true, encoding: .utf8)
                let why = remove(name)
                XCTAssertTrue(why.hasPrefix("fatal: '\(path)' contains modified or untracked files, use --force to delete it"), why)
                XCTAssertEqual(why.contains("a file that uses one (f) can show as changed when it isn't"), guarded, why)
                XCTAssertEqual(try String(contentsOfFile: path + "/" + file, encoding: .utf8), "two\n")
                if file == "f" { try "one\n".write(toFile: path + "/f", atomically: true, encoding: .utf8) }
            }
            try FileManager.default.removeItem(atPath: path + "/new")
            trap.touch(path)
            _ = trap.sprung()
            XCTAssertEqual(remove(name), "")
            XCTAssertEqual(trap.sprung(), guarded ? [] : ["filter"])
            XCTAssertFalse(FileManager.default.fileExists(atPath: path))
            XCTAssertFalse(try GitTrap.git(work, "worktree", "list").contains(path))
        }
    }

    /// What git won't remove, or only if forced, is as it was.
    func testRemovingAWorktreeIsRefusedAsBefore() throws {
        var answers: [[String]] = []
        for guarded in [false, true] {
            SandboxedCheckouts.path = root + "/\(guarded).json"
            var said: [String] = []
            for state in ["submodule", "locked", "no .git", "gone"] {
                let path = root + "/w"
                try GitTrap.git(work, "worktree", "add", "-q", "-B", "w", path)
                if guarded { try sandboxed(path) }
                switch state {
                case "submodule":
                    try FileManager.default.removeItem(atPath: path + "/nested")
                    try FileManager.default.copyItem(atPath: nested, toPath: path + "/nested")
                case "locked": try GitTrap.git(work, "worktree", "lock", path)
                case "no .git": try FileManager.default.removeItem(atPath: path + "/.git")
                default: try FileManager.default.removeItem(atPath: path)
                }
                _ = trap.sprung()
                said.append(remove("w"))
                XCTAssertEqual(trap.sprung(), [], state)
                XCTAssertEqual(FileManager.default.fileExists(atPath: path), state != "gone", state)
                if state == "locked" { try GitTrap.git(work, "worktree", "unlock", path) }
                if state == "no .git" { try FileManager.default.removeItem(atPath: path) }
                if state != "gone" { XCTAssertEqual(remove("w", force: true), "", state) }
                XCTAssertEqual(trap.sprung(), [], "forced: \(state)")
            }
            answers.append(said)
        }
        XCTAssertEqual(answers[1], answers[0])
        XCTAssertTrue(answers[0][0].contains("containing submodules"), answers[0][0])
        XCTAssertEqual(answers[0][3], "")
    }

    /// A nested repository the index has, gone or something else by now, is
    /// staged, fingerprinted and snapshotted as git does with no sandbox.
    func testANestedRepositoryThatIsGoneIsStagedAndSnapshotted() throws {
        let states: [(String, (String) throws -> Void)] = [
            ("gone", { _ in }),
            ("a file", { try "x\n".write(toFile: $0, atomically: true, encoding: .utf8) }),
            ("an empty folder", { try FileManager.default.createDirectory(atPath: $0, withIntermediateDirectories: true) }),
            ("a folder of files", {
                try FileManager.default.createDirectory(atPath: $0, withIntermediateDirectories: true)
                try "x\n".write(toFile: $0 + "/x", atomically: true, encoding: .utf8)
            }),
        ]
        for (state, make) in states {
            try? FileManager.default.removeItem(atPath: nested)
            try make(nested)
            try write("\(state)\n", "file.txt")
            func answers() throws -> [String] {
                var out = [Verify.treeFingerprint(work) ?? "none", "\(try GitService().status(repositoryRoot: work).map(\.path))"]
                let service = TurnSnapshotService()
                let snapshot = try service.takeSnapshot(paneID: UUID(), repositoryRoot: work)
                out.append(try GitTrap.git(work, "ls-tree", "-r", snapshot.commit))
                out.append("\(try service.changesSinceSnapshot(commit: "HEAD", repositoryRoot: work).map { "\($0.status) \($0.path)" })")
                let stagings: [() throws -> Bool] = [
                    { try GitService().stage(path: "nested", repositoryRoot: self.work) },
                    { try self.git(self.work, "add", "-A").succeeded }, { try self.git(self.work, "add", ".").succeeded },
                ]
                for stage in stagings {
                    out.append("\(try stage())" + (try GitTrap.git(work, "ls-files", "-s")))
                    try GitTrap.git(work, "reset", "-q")
                }
                return out
            }
            SandboxedCheckouts.path = root + "/none.json"
            let plain = try answers()
            if state == "gone" {
                XCTAssertFalse(plain[2].contains("nested"), plain[2])
                XCTAssertTrue(plain[4].hasPrefix("true"), plain[4])
                XCTAssertFalse(plain[4].contains("nested"), plain[4])
            }
            SandboxedCheckouts.path = root + "/checkouts.json"
            try sandboxed()
            XCTAssertEqual(try answers(), plain, state)
        }
        XCTAssertEqual(trap.sprung(), [])
    }

    // MARK: - Making a worktree, whose branch or folder has config of its own

    private enum Maker: CaseIterable { case core, daemon }

    private var controlSocket: String { root + "/c" }
    private var daemonSocket: String { root + "/d" }
    private var addedPath: String { WorktreeCore.worktreePath(forBranch: "new", repoRoot: work) }

    /// This process and the cortlandd it starts, with a home folder of their
    /// own and one list of sandboxed checkouts. Calls `body` with the pane
    /// cortlandd has in the checkout.
    private func withDaemon(_ body: (String) throws -> Void) throws {
        let home = root + "/home", oldHome = getenv("HOME").map { String(cString: $0) }
        try FileManager.default.createDirectory(atPath: home + "/.config/cortland", withIntermediateDirectories: true)
        setenv("HOME", home, 1)
        defer { if let oldHome { setenv("HOME", oldHome, 1) } else { unsetenv("HOME") } }
        SandboxedCheckouts.path = home + "/.config/cortland/sandboxed-checkouts.json"
        try "".write(toFile: root + "/config.toml", atomically: true, encoding: .utf8)

        let daemon = Process()
        daemon.executableURL = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("cortlandd")
        daemon.arguments = ["--socket", daemonSocket, "--control-socket", controlSocket, "--config", root + "/config.toml",
                            "--idle-timeout", "60000"]
        daemon.environment = ["HOME": home, "PATH": "/usr/bin:/bin"]
        daemon.currentDirectoryURL = URL(fileURLWithPath: root)
        daemon.standardError = FileHandle.nullDevice
        try daemon.run()
        defer {
            daemon.terminate()
            daemon.waitUntilExit()
        }
        let end = Date() + 10
        while !(DaemonSocket.isControlSocketAlive(daemonSocket) && DaemonSocket.isControlSocketAlive(controlSocket)) {
            guard Date() < end else { return XCTFail("cortlandd never listened") }
            usleep(20_000)
        }

        let pane = UUID().uuidString.lowercased(), fd = try DaemonSocket.connect(daemonSocket)
        defer { close(fd) }
        let hello = try DaemonMessage.hello(version: DaemonProtocol.protocolVersion).encoded()
        let spawn = try DaemonMessage.spawn(SpawnRequest(
            sessionId: pane, program: "/bin/cat", args: [], cwd: work, env: ["PATH=/usr/bin:/bin", "HOME=" + home],
            replaceEnv: true, cols: 80, rows: 24, meta: ["paneId": .string(pane), "cwd": .string(work)])).encoded()
        try FileHandle(fileDescriptor: fd).write(contentsOf: hello + spawn)
        while !"\(try ask(["action": "pane_list"]))".contains(pane) {
            guard Date() < end else { return XCTFail("cortlandd never had the pane") }
            usleep(20_000)
        }
        try body(pane)
    }

    /// cortlandd's answer on its control socket.
    private func ask(_ request: [String: Any]) throws -> [String: Any] {
        let fd = try DaemonSocket.connect(controlSocket), handle = FileHandle(fileDescriptor: fd)
        defer { close(fd) }
        var timeout = timeval(tv_sec: 30, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        try handle.write(contentsOf: JSONSerialization.data(withJSONObject: request) + Data("\n".utf8))
        shutdown(fd, SHUT_WR)
        let answer = try handle.readToEnd() ?? Data()
        return try XCTUnwrap(JSONSerialization.jsonObject(with: answer) as? [String: Any])
    }

    /// Makes a worktree on the branch "new": why it wasn't, "" when it was.
    private func add(_ maker: Maker, _ pane: String, sandboxWritable: Bool = false) throws -> String {
        switch maker {
        case .core:
            do {
                let path = try WorktreeCore().ensureWorktree(forBranch: "new", directory: work, sandboxWritable: sandboxWritable)
                XCTAssertEqual(Sandbox.realPath(path), addedPath)
                return ""
            } catch CortlandCore.WorktreeError.gitFailed(let why) { return why }
        case .daemon:
            let answer = try ask(["action": "pane_split", "pane_id": pane, "direction": "right", "worktree": "new",
                                  "command": ["/bin/cat"]])
            if answer["ok"] as? Bool == true { return "" }
            return try XCTUnwrap(answer["error"] as? String)
        }
    }

    /// Takes away the worktree and the branch, if they're there.
    private func removeAdded() throws {
        if FileManager.default.fileExists(atPath: addedPath) {
            try GitTrap.git(work, "worktree", "remove", "--force", addedPath)
        }
        if try !GitTrap.git(work, "branch", "--list", "new").isEmpty { try GitTrap.git(work, "branch", "-D", "new") }
        _ = trap.sprung()
    }

    private func assertNothingWasMade(branchKept: Bool, _ what: String) throws {
        XCTAssertFalse(FileManager.default.fileExists(atPath: addedPath), what)
        XCTAssertEqual(try GitTrap.git(work, "worktree", "list", "--porcelain").components(separatedBy: "worktree ").count, 2, what)
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: work + "/.git/worktrees")) ?? [], [], what)
        XCTAssertEqual(try !GitTrap.git(work, "branch", "--list", "new").isEmpty, branchKept, what)
    }

    /// Both ways of making one, on a branch that's there and one that isn't,
    /// with `config` in a file only the new worktree includes, by its branch
    /// and by its folder. `current`: config for this checkout's branch alone.
    /// `homeAttributes`: git's default file of them. `guarded` gets what to say and what `add` said.
    private func eachWorktree(config: String, current: String? = nil, homeAttributes: String? = nil, plain: Set<String>, guarded: (Bool, String, String) throws -> Void) throws {
        let mine = root + "/mine.gitconfig"
        if let current {
            try current.write(toFile: root + "/main.gitconfig", atomically: true, encoding: .utf8)
            try GitTrap.git(work, "config", "includeIf.onbranch:main.path", root + "/main.gitconfig")
        }
        try config.write(toFile: mine, atomically: true, encoding: .utf8)
        try withDaemon { pane in
            if let homeAttributes {
                try FileManager.default.createDirectory(atPath: root + "/home/.config/git", withIntermediateDirectories: true)
                try homeAttributes.write(toFile: root + "/home/.config/git/attributes", atomically: true, encoding: .utf8)
            }
            for condition in ["onbranch:new", "gitdir:**/worktrees/new"] {
                try GitTrap.git(work, "config", "includeIf.\(condition).path", mine)
                XCTAssertNil(try? GitTrap.git(work, "config", "--get-regexp", "^(filter|hook)\\."), "this checkout has none of it")
                for maker in Maker.allCases {
                    for exists in [true, false] {
                        let what = "\(condition), \(maker), \(exists ? "an existing branch" : "-b")"
                        try? FileManager.default.removeItem(atPath: SandboxedCheckouts.path)
                        SandboxedCheckouts.path = SandboxedCheckouts.path
                        if exists { try GitTrap.git(work, "branch", "new") }
                        _ = trap.sprung()
                        XCTAssertEqual(try add(maker, pane), "", what)
                        XCTAssertEqual(trap.sprung(), plain, "with no sandbox, \(what)")
                        try removeAdded()

                        try sandboxed()
                        if exists { try GitTrap.git(work, "branch", "new") }
                        _ = trap.sprung()
                        let said = try add(maker, pane)
                        XCTAssertEqual(trap.sprung(), [], what)
                        try guarded(exists, what, said)
                        try removeAdded()
                    }
                }
                try GitTrap.git(work, "config", "--unset", "includeIf.\(condition).path")
            }
        }
    }

    private var filterConfig: String { "[filter \"trap\"]\n\tsmudge = '\(root)/trap' filter\n" }
    /// Apple's git 2.54 asks this checkout's config for post-checkout, and the new worktree's for the other.
    private var hookConfig: String {
        "[hook \"trap\"]\n\tcommand = '\(root)/trap' hook\n\tevent = post-checkout\n\tevent = post-index-change\n"
    }

    private func commitFiltered(_ attributes: String = "*.bin filter=trap\n") throws {
        try write(attributes, ".gitattributes")
        try write("one\n", "a.bin")
        try GitTrap.git(work, "add", "--", ".gitattributes", "a.bin")
        try GitTrap.git(work, "commit", "-qm", "filtered")
    }

    /// Refused for the filter, whichever files it would touch.
    private func assertRefused(_ exists: Bool, _ what: String, _ said: String) throws {
        try assertRefused(exists, what, said, for: "the filter trap (\(root)/mine.gitconfig)")
    }

    private func assertRefused(_ exists: Bool, _ what: String, _ said: String, for names: String) throws {
        XCTAssertTrue(said.contains("Cortland did not run git worktree: a sandboxed agent works in this checkout, and the new worktree's git "
            + "config can define what this checkout's doesn't: \(names). Run it in a terminal."), "\(what): \(said)")
        try assertNothingWasMade(branchKept: exists, what)
    }

    func testAHookOnlyTheNewWorktreesConfigDefinesIsRefused() throws {
        try eachWorktree(config: hookConfig, plain: ["hook"]) {
            try assertRefused($0, $1, $2, for: "the hook trap (\(root)/mine.gitconfig)")
        }
    }

    func testAFilterOnlyTheNewWorktreesConfigDefinesIsRefused() throws {
        // Even one no file uses.
        try eachWorktree(config: filterConfig, plain: [], guarded: assertRefused)
        try commitFiltered()
        let file = root + "/mine.gitconfig"
        try eachWorktree(config: filterConfig + hookConfig, plain: ["hook", "filter"]) {
            try assertRefused($0, $1, $2, for: "the filter trap (\(file)), the hook trap (\(file))")
        }
    }

    /// Filters and hooks this checkout has too are off, and refuse only for a
    /// file that uses one; other config of the new worktree's own is no reason.
    func testWhatBothConfigsDefineIsAsBefore() throws {
        let mine = root + "/mine.gitconfig"
        for (key, value) in [("filter.trap.smudge", "'\(root)/trap' filter"), ("hook.trap.command", "'\(root)/trap' hook"),
                             ("hook.trap.event", "post-index-change"), ("includeIf.onbranch:new.path", mine)] {
            try GitTrap.git(work, "config", key, value)
        }
        try (filterConfig + hookConfig + "[user]\n\tname = Other\n").write(toFile: mine, atomically: true, encoding: .utf8)
        try withDaemon { pane in
            try sandboxed()
            _ = trap.sprung()
            for maker in Maker.allCases {
                XCTAssertEqual(try add(maker, pane), "")
                XCTAssertEqual(try String(contentsOfFile: addedPath + "/file.txt", encoding: .utf8), "one\n")
                XCTAssertEqual(trap.sprung(), [], "\(maker)")
                try removeAdded()
            }
            try commitFiltered()
            _ = trap.sprung()
            for maker in Maker.allCases {
                let said = try add(maker, pane)
                XCTAssertTrue(said.contains("so git's filters are off here, and these files use one: a.bin. Run it in a terminal. The filter: trap."), said)
                XCTAssertEqual(trap.sprung(), [], "\(maker)")
                try assertNothingWasMade(branchKept: false, "\(maker)")
            }
        }
    }

    /// The attributes that name the filter can be config of its own too.
    func testAttributesOnlyTheNewWorktreesConfigNamesCount() throws {
        try commitFiltered("")
        try "*.bin filter=trap\n".write(toFile: root + "/attributes", atomically: true, encoding: .utf8)
        try eachWorktree(config: filterConfig + "[core]\n\tattributesFile = \(root)/attributes\n", plain: ["filter"], guarded: assertRefused)

        // A relative path is from the new worktree: there's no such file from here.
        try FileManager.default.removeItem(atPath: root + "/attributes")
        let beside = (addedPath as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: beside, withIntermediateDirectories: true)
        try "*.bin filter=trap\n".write(toFile: beside + "/attrs", atomically: true, encoding: .utf8)
        XCTAssertFalse(FileManager.default.fileExists(atPath: work + "/../attrs"))
        for path in ["../attrs", "./../attrs"] {
            try eachWorktree(config: filterConfig + "[core]\n\tattributesFile = \(path)\n", plain: ["filter"], guarded: assertRefused)
        }
    }

    /// HEAD in the new worktree's config is its own commit, not this checkout's.
    func testAttributesFromATreeBeforeTheNewBranchsCommitCount() throws {
        try GitTrap.git(work, "checkout", "-q", "-b", "ahead")
        try commitFiltered()
        try commitFiltered("")
        try GitTrap.git(work, "checkout", "-q", "main")
        let mine = root + "/mine.gitconfig"
        try GitTrap.git(work, "config", "includeIf.onbranch:new.path", mine)
        try withDaemon { pane in
            for tree in ["HEAD~1", "@~1"] {
                try (filterConfig + "[attr]\n\ttree = \(tree)\n").write(toFile: mine, atomically: true, encoding: .utf8)
                for maker in Maker.allCases {
                    try? FileManager.default.removeItem(atPath: SandboxedCheckouts.path)
                    SandboxedCheckouts.path = SandboxedCheckouts.path
                    try GitTrap.git(work, "branch", "new", "ahead")
                    _ = trap.sprung()
                    XCTAssertEqual(try add(maker, pane), "")
                    XCTAssertEqual(trap.sprung(), ["filter"], "with no sandbox, \(tree) \(maker)")
                    try removeAdded()

                    try sandboxed()
                    try GitTrap.git(work, "branch", "new", "ahead")
                    _ = trap.sprung()
                    try assertRefused(true, "\(tree) \(maker)", add(maker, pane))
                    XCTAssertEqual(trap.sprung(), [])
                    try removeAdded()
                }
            }
        }
    }

    /// This branch's config turns git's default attributes off; the new one's doesn't.
    func testGitsDefaultAttributesCountWhereOnlyThisBranchReplacesThem() throws {
        try commitFiltered("")
        try eachWorktree(config: filterConfig, current: "[core]\n\tattributesFile = /dev/null\n",
                         homeAttributes: "*.bin filter=trap\n", plain: ["filter"], guarded: assertRefused)
    }

    /// The new worktree's config takes attributes from another commit.
    func testAttributesFromATreeOnlyTheNewWorktreesConfigNamesCount() throws {
        try commitFiltered()
        try GitTrap.git(work, "tag", "attributes")
        try commitFiltered("")
        try eachWorktree(config: filterConfig + "[attr]\n\ttree = attributes\n", plain: ["filter"], guarded: assertRefused)
        // Or from one named by the branch -b has yet to make.
        try commitFiltered()
        try commitFiltered("")
        try eachWorktree(config: filterConfig + "[attr]\n\ttree = new~1\n", plain: ["filter"], guarded: assertRefused)
    }

    /// And matches them in either case, where this checkout doesn't.
    func testAttributesMatchedInEitherCaseCount() throws {
        try commitFiltered("*.BIN filter=trap\n")
        try GitTrap.git(work, "config", "core.ignoreCase", "false")
        try eachWorktree(config: filterConfig + "[core]\n\tignoreCase = true\n", plain: ["filter"], guarded: assertRefused)
    }

    /// A later rule, in the other case, that takes the filter away again only
    /// where case doesn't matter.
    func testAttributesMatchedInTheirOwnCaseCount() throws {
        try commitFiltered("*.bin filter=trap\n*.BIN -filter\n")
        try GitTrap.git(work, "config", "core.ignoreCase", "false")
        try eachWorktree(config: filterConfig, plain: ["filter"], guarded: assertRefused)
        // And where only the new worktree tells them apart.
        try GitTrap.git(work, "config", "core.ignoreCase", "true")
        try eachWorktree(config: filterConfig + "[core]\n\tignoreCase = false\n", plain: ["filter"], guarded: assertRefused)
    }

    /// Each file can be read alone, but not as git would read them together.
    func testAWorktreeWhoseIncludesGitCantFollowIsRefused() throws {
        func chain(_ length: Int) throws -> String {
            for i in 1...length {
                let next = i < length ? "[include]\n\tpath = \(root)/chain\(i + 1)\n" : hookConfig
                try next.write(toFile: root + "/chain\(i)", atomically: true, encoding: .utf8)
            }
            return root + "/chain1"
        }
        let itself = root + "/itself", one = root + "/one", two = root + "/two", empty = root + "/empty"
        for (path, text) in [(itself, "[include]\n\tpath = \(itself)\n"), (one, "[include]\n\tpath = \(two)\n"),
                             (two, "[include]\n\tpath = \(one)\n"), (empty, "[include]\n\tpath\n")] {
            try text.write(toFile: path, atomically: true, encoding: .utf8)
        }
        try withDaemon { pane in
            for path in [itself, one, empty, try chain(11)] {
                try GitTrap.git(work, "config", "includeIf.onbranch:new.path", path)
                XCTAssertThrowsError(try GitTrap.git(work, "worktree", "add", "-q", "-b", "new", addedPath), "git can't read \(path)")
                try removeAdded()
                try sandboxed()
                for maker in Maker.allCases {
                    for exists in [true, false] {
                        if exists { try GitTrap.git(work, "branch", "new") }
                        let said = try add(maker, pane)
                        XCTAssertTrue(said.contains("Cortland did not run git worktree: git can't read \(root)/"), "\(path): \(said)")
                        try assertNothingWasMade(branchKept: exists, "\(path) \(maker) \(exists)")
                        try removeAdded()
                    }
                }
            }
            // As deep as git goes.
            try GitTrap.git(work, "config", "includeIf.onbranch:new.path", try chain(10))
            _ = trap.sprung()
            for maker in Maker.allCases {
                let said = try add(maker, pane)
                XCTAssertTrue(said.contains("the hook trap (\(root)/chain10)"), said)
                XCTAssertEqual(trap.sprung(), [])
                try assertNothingWasMade(branchKept: false, "\(maker)")
            }
        }
    }

    /// Whether they set a filter or a hook, git can't say: broken, closed, and
    /// one whose path would lead elsewhere from the new worktree's own config.
    func testAWorktreeWhoseConfigCantBeReadIsRefused() throws {
        let mine = root + "/mine.gitconfig"
        try GitTrap.git(work, "config", "includeIf.onbranch:new.path", mine)
        try withDaemon { pane in
            try sandboxed()
            for (text, mode) in [("[hook\n", 0o644), (hookConfig, 0)] {
                try? FileManager.default.removeItem(atPath: mine)
                try text.write(toFile: mine, atomically: true, encoding: .utf8)
                chmod(mine, mode_t(mode))
                for maker in Maker.allCases {
                    let said = try add(maker, pane)
                    XCTAssertTrue(said.contains("git can't read \(mine), which may set filters or hooks for the new worktree"), said)
                    try assertNothingWasMade(branchKept: false, "\(maker) \(text)")
                }
            }
            try GitTrap.git(work, "config", "--unset", "includeIf.onbranch:new.path")
            try GitTrap.git(work, "config", "extensions.worktreeConfig", "true")
            try GitTrap.git(work, "config", "--worktree", "include.path", "../../elsewhere")
            for maker in Maker.allCases {
                let said = try add(maker, pane)
                XCTAssertTrue(said.contains("a sandboxed agent works here and can write ../../elsewhere"), said)
                try assertNothingWasMade(branchKept: false, "\(maker)")
            }
            XCTAssertTrue(try git(work, "rebase", "main").succeeded, "only a new worktree has a copy of it")
        }
        XCTAssertEqual(trap.sprung(), [])
    }

    /// The person's own, in a checkout nothing sandboxed works in.
    func testThePersonsPostCheckoutHookRunsOnce() throws {
        let hooks = root + "/hooks"
        try FileManager.default.createDirectory(atPath: hooks, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: work + "/.git/hooks", withIntermediateDirectories: true)
        func ran() -> String {
            defer { _ = trap.sprung() }
            return (try? String(contentsOfFile: trap.marker, encoding: .utf8)) ?? ""
        }
        try withDaemon { pane in
            for folder in [work + "/.git/hooks", hooks] {
                let hook = folder + "/post-checkout"
                try "#!/bin/sh\necho \"$PWD $3\" >> '\(trap.marker)'\n".write(toFile: hook, atomically: true, encoding: .utf8)
                chmod(hook, 0o755)
                if folder == hooks { try GitTrap.git(work, "config", "core.hooksPath", hooks) }
                for maker in Maker.allCases {
                    for exists in [true, false] {
                        if exists { try GitTrap.git(work, "branch", "new") }
                        _ = ran()
                        XCTAssertEqual(try add(maker, pane), "")
                        XCTAssertEqual(ran(), addedPath + " 1\n", "\(folder) \(maker) \(exists)")
                        try removeAdded()
                    }
                }
                XCTAssertEqual(try add(.core, pane, sandboxWritable: true), "")
                XCTAssertEqual(ran(), "", folder)
                try removeAdded()
            }
        }
    }

    /// As RealCommitsTests has it, but here git runs through the script.
    func testGitReadsTheRealCommitsHereToo() throws {
        let lying = try LyingRepository(at: work)
        try sandboxed()
        let diff = ["diff", "--name-only", "main...item"]
        XCTAssertEqual(SandboxedGit.command(diff, directory: work).executable, "/bin/bash")
        for lie in GitLie.allCases {
            try lying.telling(lie) {
                for (name, run) in GitRunners.all {
                    for caller in [nil, ["GIT_GRAFT_FILE": lying.graftsFile]] {
                        let r = try run(SandboxedGit.executable, diff, work, caller)
                        XCTAssertEqual(LyingRepository.files(r.stdout), LyingRepository.real, "\(name), \(lie)")
                        XCTAssertEqual(r.stderr, "", "\(name), \(lie)")
                    }
                }
            }
        }
    }

    func testOtherCheckoutsRunGitAsAsked() throws {
        try sandboxed()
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
