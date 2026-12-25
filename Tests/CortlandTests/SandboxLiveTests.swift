import CortlandCore
import XCTest

/// Commands run under the real profile with sandbox-exec, in a temporary home.
/// macOS doesn't allow a sandbox in a sandbox, so these are skipped where the
/// tests themselves run in one (.cortland/test and CI's Test step).
final class SandboxLiveTests: XCTestCase {
    private var fixture: SandboxFixture!

    override func setUpWithError() throws {
        fixture = try SandboxFixture()
        let probe = try fixture.run(["/usr/bin/sandbox-exec", "-p", "(version 1)(allow default)(deny file-write* (literal \"/x\"))", "/usr/bin/true"])
        try XCTSkipIf(probe.output.contains("sandbox_apply: Operation not permitted"),
                      "already in a sandbox: run this class outside one")
        XCTAssertEqual(probe.status, 0, probe.output)
    }

    override func tearDownWithError() throws { fixture.remove() }

    /// `script`'s status and output, run by sh in the sandbox.
    private func sh(_ script: String, _ sandbox: Sandbox? = nil, in folder: String? = nil) throws -> (status: Int32, output: String) {
        try fixture.run(["/usr/bin/sandbox-exec", "-p", (sandbox ?? fixture.sandbox()).profile, "/bin/sh", "-c", script], in: folder)
    }

    private func assertWorks(_ script: String, _ sandbox: Sandbox? = nil, in folder: String? = nil, line: UInt = #line) throws {
        let result = try sh(script, sandbox, in: folder)
        XCTAssertEqual(result.status, 0, "\(script): \(result.output)", line: line)
    }

    /// Fails because the sandbox denied it, not for some other reason.
    private func assertDenied(_ script: String, _ sandbox: Sandbox? = nil, in folder: String? = nil, line: UInt = #line) throws {
        let result = try sh(script, sandbox, in: folder)
        XCTAssertNotEqual(result.status, 0, script, line: line)
        XCTAssertTrue(result.output.contains("Operation not permitted"), "\(script): \(result.output)", line: line)
    }

    func testWritesOnlyWhatIsOpen() throws {
        try fixture.makeRepository()
        let home = fixture.home
        try fixture.makeFolder(home + "/Library/Caches")
        try fixture.makeFolder(home + "/notes")
        try assertWorks("echo two > file.txt && mkdir sub && echo x > sub/new && rm -r sub")
        XCTAssertEqual(fixture.read(fixture.workspace + "/file.txt"), "two\n")
        try assertWorks("echo x > \"$TMPDIR/t\" && echo x > ~/Library/Caches/c && echo x > ~/.claude/history.jsonl && echo {} > ~/.claude.json")
        try assertWorks("echo {} > \"$TMPDIR/j\" && mv \"$TMPDIR/j\" ~/.claude.json")
        try assertWorks("mkdir ~/.cache ~/.pi && echo x > ~/.cache/c && echo x > /dev/null")
        try assertDenied("echo x > ~/outside")
        try assertDenied("echo x > ~/notes/n")
        try assertDenied("echo x > ~/.zshrc")
        XCTAssertNil(fixture.read(home + "/outside"))
        let extra = fixture.sandbox(rw: ["~/notes"])
        try assertWorks("echo x > ~/notes/n", extra)
    }

    func testCredentialsCannotBeRead() throws {
        try assertDenied("cat ~/.ssh/id_test")
        try assertDenied("ls ~/.ssh")
        try assertDenied("ln ~/.ssh/id_test ./copy")
        try assertDenied("echo x > ~/.netrc")
        let extra = fixture.sandbox(ro: ["~/.ssh"])
        try assertWorks("cat ~/.ssh/id_test", extra)
        try assertDenied("echo x > ~/.ssh/config", extra)
    }

    func testALinkDoesNotOpenACredential() throws {
        try FileManager.default.createSymbolicLink(atPath: fixture.workspace + "/.envrc",
                                                   withDestinationPath: fixture.home + "/.ssh/id_test")
        try assertDenied("cat .envrc")
        try assertDenied("cat ~/.ssh/id_test")
        let exempt = fixture.sandbox(ro: ["~/.ssh/id_test"])
        for path in [".envrc", "~/.ssh/id_test"] {
            let result = try sh("cat \(path)", exempt)
            XCTAssertEqual(result.output, "secret\n", path)
        }
        try assertDenied("echo x > .envrc", exempt)
        try assertDenied("ls ~/.ssh", exempt)
    }

    /// Repositories deep down, in build output, bare or behind a link.
    func testNestedGitConfigAndHooksCannotBeWritten() throws {
        try fixture.makeRepository()
        let work = fixture.workspace
        try fixture.makeRepository(work + "/.build/checkouts/Dep")
        try fixture.makeRepository(work + "/node_modules/a/b/c/d/e/f")
        try fixture.git("clone", "-q", "--bare", work + "/.build/checkouts/Dep", work + "/.build/repositories/Dep-1")
        try fixture.makeFolder(work + "/linked")
        try FileManager.default.createSymbolicLink(atPath: work + "/linked/.git", withDestinationPath: "../.build/checkouts/Dep/.git")
        for path in [".build/checkouts/Dep/.git", "node_modules/a/b/c/d/e/f/.git", ".build/repositories/Dep-1"] {
            try assertDenied("echo x >> \(path)/config")
            try assertDenied("echo x > \(path)/hooks/pre-commit")
            try fixture.run(["/bin/rm", "-r", "\(work)/\(path)/hooks", "\(work)/\(path)/config"])
            try assertDenied("mkdir \(path)/hooks")
            try assertDenied("echo x > \(path)/config")
        }
        try assertDenied("mv .build moved")
        try assertDenied("rm linked/.git")
        try assertWorks("echo x > .build/output && echo two > file.txt && git commit -qam two")
    }

    /// The profile comes first, then the repositories, made outside.
    func testRepositoriesMadeLater() throws {
        try fixture.makeRepository()
        try fixture.makeRepository(fixture.home + "/lib")
        let work = fixture.workspace
        for name in ["HEAD", "objects", "refs"] { try fixture.write("", to: work + "/odd/" + name) }
        let sandbox = fixture.sandbox()
        try fixture.makeRepository(work + "/new/tool")
        try fixture.makeRepository(work + "/odd/deep/tool")
        try fixture.git("-c", "protocol.file.allow=always", "submodule", "--quiet", "add", fixture.home + "/lib", "lib")
        try fixture.git("commit", "-qm", "lib")
        for path in ["new/tool/.git", "odd/deep/tool/.git", ".git/modules/lib"] {
            try assertDenied("echo x >> \(path)/config", sandbox)
            try assertDenied("echo x > \(path)/hooks/pre-commit", sandbox)
            try fixture.run(["/bin/rm", "-r", "\(work)/\(path)/hooks", "\(work)/\(path)/config"])
            try assertDenied("mkdir \(path)/hooks", sandbox)
            try assertDenied("mkdir \(path)/HOOKS", sandbox)
            try assertDenied("echo x > \(path)/config", sandbox)
        }
        try assertDenied("echo 'gitdir: evil' > lib/.git", sandbox)
        try assertDenied("mv new/tool/.git new/tool/moved", sandbox)
        try assertDenied("mkdir other && mkdir other/.git", sandbox)
        try assertDenied("mkdir another && echo 'gitdir: evil' > another/.git", sandbox)
        try assertWorks("echo two > file.txt && git add file.txt && git commit -qm two", sandbox)
        try assertWorks("echo x > .gitignore && mkdir -p src/config && echo x > src/config/hooks", sandbox)
    }

    func testASubmoduleMadeLaterInALinkedWorktree() throws {
        try fixture.makeRepository()
        try fixture.makeRepository(fixture.home + "/lib")
        let linked = try fixture.makeWorktree()
        let sandbox = fixture.sandbox(linked)
        try fixture.git("-c", "protocol.file.allow=always", "submodule", "--quiet", "add", fixture.home + "/lib", "lib", in: linked)
        let module = fixture.workspace + "/.git/worktrees/linked/modules/lib"
        try assertDenied("echo x >> '\(module)/config'", sandbox, in: linked)
        try assertDenied("echo x > '\(module)/hooks/pre-commit'", sandbox, in: linked)
        try assertWorks("git commit -qm lib", sandbox, in: linked)
        try assertWorks("cd lib && echo two > file.txt && git commit -qam two", sandbox, in: linked)
    }

    /// A pane's own terminal and ones made inside work; another pane's doesn't.
    func testTerminals() throws {
        var main: Int32 = -1, other: Int32 = -1
        XCTAssertEqual(openpty(&main, &other, nil, nil, nil), 0)
        defer { close(main); close(other) }
        let otherPath = String(cString: try XCTUnwrap(ttyname(other)))
        XCTAssertTrue(otherPath.hasPrefix("/dev/ttys"), otherPath)
        try assertDenied("echo x > \(otherPath)")
        try assertWorks("echo x > /dev/null && echo x > /dev/stdout && echo x > /dev/stderr && echo x | tee /dev/fd/1")

        // As a pane is: the program starts in a terminal made outside.
        let profile = fixture.sandbox().profile
        let pane = try fixture.run(["/usr/bin/script", "-q", "/dev/null", "/usr/bin/sandbox-exec", "-p", profile,
                                    "/bin/zsh", "-fic", "echo typed > /dev/tty; [[ -o zle ]] && echo editing; stty -a > /dev/null && echo sized"])
        for word in ["typed", "editing", "sized"] { XCTAssertTrue(pane.output.contains(word), pane.output) }
        // One made inside, opened by name.
        let inner = try sh("/usr/bin/script -q /dev/null /bin/sh -c 'echo inner > \"$(tty)\"'")
        XCTAssertTrue(inner.output.contains("inner"), inner.output)
        XCTAssertFalse(inner.output.contains("not permitted"), inner.output)
    }

    /// A linked worktree keeps its submodules' git directories in its own.
    func testALinkedWorktreesSubmodules() throws {
        try fixture.makeRepository()
        try fixture.makeRepository(fixture.home + "/lib")
        let linked = try fixture.makeWorktree()
        try fixture.git("-c", "protocol.file.allow=always", "submodule", "--quiet", "add", fixture.home + "/lib", "lib", in: linked)
        try fixture.git("commit", "-qm", "lib", in: linked)
        let module = fixture.workspace + "/.git/worktrees/linked/modules/lib"
        XCTAssertNotNil(fixture.read(module + "/config"))
        let sandbox = fixture.sandbox(linked)
        try assertDenied("echo x >> '\(module)/config'", sandbox, in: linked)
        try assertDenied("echo x > '\(module)/hooks/pre-commit'", sandbox, in: linked)
        try assertDenied("mv '\(module)' '\(module)2'", sandbox, in: linked)
        try assertWorks("cd lib && echo two > file.txt && git commit -qam two", sandbox, in: linked)
        try assertWorks("git commit -qam 'move lib'", sandbox, in: linked)
        try fixture.run(["/bin/rm", "-r", module + "/hooks", module + "/config"])
        try assertDenied("mkdir '\(module)/hooks'", sandbox, in: linked)
        try assertDenied("echo x > '\(module)/config'", sandbox, in: linked)
    }

    func testGitConfigAndHooksCannotBeWritten() throws {
        try fixture.makeRepository()
        try fixture.makeRepository(fixture.workspace + "/vendor/tool")
        let config = fixture.read(fixture.workspace + "/.git/config")
        let hooks = fixture.workspace + "/.git/hooks"
        try assertDenied("echo x >> .git/config")
        try assertDenied("echo x > .git/hooks/pre-commit")
        try assertDenied("git config core.fsmonitor ./evil")
        try assertDenied("echo x >> vendor/tool/.git/config")
        // Around them: under other names, or with their folder moved away.
        try assertDenied("ln .git/config copy")
        try assertDenied("mv .git moved")
        try assertDenied("mv vendor moved")
        try assertDenied("echo x > .GIT/Hooks/pre-commit")
        // Missing, they can't be made.
        try fixture.run(["/bin/rm", "-r", hooks])
        try fixture.run(["/bin/rm", fixture.workspace + "/vendor/tool/.git/config"])
        try assertDenied("mkdir .git/hooks")
        try assertDenied("mkdir .git/HOOKS")
        try assertDenied("ln -s ../sub .git/hooks")
        try assertDenied("mkdir sub && mv sub .git/hooks")
        try assertDenied("echo x > vendor/tool/.git/config")
        try assertDenied("echo x > .git/config.worktree")
        XCTAssertEqual(fixture.read(fixture.workspace + "/.git/config"), config)
        XCTAssertFalse(FileManager.default.fileExists(atPath: hooks))
    }

    func testARepositoryCannotBeMadeWhereThereIsNone() throws {
        try assertDenied("mkdir .git")
        try assertDenied("echo 'gitdir: evil' > .git")
    }

    func testAgentSettingsCannotBeWrittenOrMade() throws {
        try fixture.makeRepository()
        for path in [".mcp.json", ".envrc"] { try assertDenied("echo x > \(path)") }
        for path in [".claude", ".codex", ".gemini", ".agents", ".pi", ".cortland"] { try assertDenied("mkdir \(path)") }
        for path in ["settings.json", "CLAUDE.md"] { try assertDenied("echo x > ~/.claude/\(path)") }
        for path in ["hooks", "skills", "plugins", "shell-snapshots", "session-env"] { try assertDenied("mkdir ~/.claude/\(path)") }
        try fixture.makeFolder(fixture.home + "/.codex/shell_snapshots")
        try fixture.makeFolder(fixture.home + "/.claude/shell-snapshots")
        try assertDenied("echo x > ~/.codex/shell_snapshots/s.sh")
        try assertDenied("echo x > ~/.claude/shell-snapshots/s.sh")
        try assertDenied("mv ~/.claude ~/.cache")
        // A link in place of a folder the next sandbox would open.
        try assertDenied("ln -s \"$HOME\" ~/.pi")
        try assertDenied("ln -s \"$HOME\" \"$TMPDIR/l\" && mv \"$TMPDIR/l\" ~/.pi")
        try fixture.makeFolder(fixture.workspace + "/.cortland/handoffs")
        try assertWorks("echo x > .cortland/handoffs/h.md")
        try assertDenied("echo x > .cortland/task.md")
    }

    func testCommitsInAPlainRepository() throws {
        try fixture.makeRepository()
        try assertWorks("echo two > file.txt && git commit -qam two && git switch -qc topic && git commit -q --allow-empty -m three")
        XCTAssertEqual(try fixture.run(["/usr/bin/git", "log", "--format=%s"]).output, "three\ntwo\none\n")
    }

    func testCommitsInALinkedWorktree() throws {
        try fixture.makeRepository()
        let linked = try fixture.makeWorktree()
        let sandbox = fixture.sandbox(linked)
        try assertWorks("echo two > file.txt && git commit -qam two", sandbox, in: linked)
        XCTAssertEqual(try fixture.run(["/usr/bin/git", "log", "--format=%s", "linked"]).output, "two\none\n")
        let common = fixture.workspace + "/.git"
        try assertDenied("echo x >> '\(common)/config'", sandbox, in: linked)
        try assertDenied("echo x > '\(common)/hooks/pre-commit'", sandbox, in: linked)
        for pointer in ["commondir", "gitdir", "config.worktree"] {
            try assertDenied("echo x > '\(common)/worktrees/linked/\(pointer)'", sandbox, in: linked)
        }
        try assertDenied("rm .git", sandbox, in: linked)
        try assertDenied("echo x > '\(fixture.workspace)/file.txt'", sandbox, in: linked)
    }

    /// Only looks the services up. Never make a keychain call here: if the rule
    /// were wrong, it could open a dialog on the person's screen.
    func testKeychainServicesAreOutOfReach() throws {
        try fixture.write("""
        #include <stdio.h>
        #include <servers/bootstrap.h>
        int main(int count, char **names) {
            for (int i = 1; i < count; i++) {
                mach_port_t port = 0;
                printf("%s %d\\n", names[i], bootstrap_look_up(bootstrap_port, names[i], &port));
            }
        }
        """, to: fixture.root + "/look.c")
        let look = fixture.root + "/look"
        let built = try fixture.run(["/usr/bin/cc", "-o", look, look + ".c"])
        XCTAssertEqual(built.status, 0, built.output)
        let denied = ["com.apple.SecurityServer", "com.apple.securityd.xpc", "com.apple.securityd.general", "com.apple.authd",
                      "com.apple.security.agent", "com.apple.security.authhost"]
        let result = try fixture.run(["/usr/bin/sandbox-exec", "-p", fixture.sandbox(ro: ["~/Library/Keychains"]).profile, look]
            + denied + ["com.apple.trustd.agent"])
        // 1100 is BOOTSTRAP_NOT_PRIVILEGED.
        XCTAssertEqual(result.output, denied.map { "\($0) 1100\n" }.joined() + "com.apple.trustd.agent 0\n")
    }

    func testTheNetwork() throws {
        // Listening is enough: connections wait to be accepted.
        let tcp = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(tcp) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let port: UInt16 = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                XCTAssertEqual(Darwin.bind(tcp, $0, length), 0)
                XCTAssertEqual(listen(tcp, 8), 0)
                XCTAssertEqual(getsockname(tcp, $0, &length), 0)
            }
            return UInt16(bigEndian: $0.pointee.sin_port)
        }
        let control = try listenUnix(fixture.controlSocket)
        defer { close(control) }
        let daemon = try listenUnix(fixture.daemonSocket)
        defer { close(daemon) }

        let connect = "/usr/bin/nc -v -w 2 -z 127.0.0.1 \(port)"
        // perl, since nc waits on a Unix socket that says nothing.
        func unix(_ path: String) -> String {
            "/usr/bin/perl -MIO::Socket::UNIX -e 'IO::Socket::UNIX->new(Peer => $ARGV[0]) or die \"$!\\n\"' '\(path)'"
        }
        let offline = fixture.sandbox(network: false)
        try assertWorks(connect)
        try assertDenied(connect, offline)
        for sandbox in [fixture.sandbox(), offline] {
            try assertWorks(unix(fixture.controlSocket), sandbox)
            try assertDenied(unix(fixture.daemonSocket), sandbox)
        }
    }

    private func listenUnix(_ path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        XCTAssertLessThan(path.utf8.count, 104)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        XCTAssertEqual(bound, 0)
        XCTAssertEqual(listen(fd, 8), 0)
        return fd
    }
}
