import CortlandCore
import TOMLKit
import XCTest
@testable import Cortland

/// A home, a workspace and temporary folders to sandbox, all in one temporary
/// folder. The user folder is one in it too: the real one holds them all, and
/// would make everything here writable.
extension PaneLaunch.SandboxState {
    /// To compare how confined two are.
    var withoutRules: Self {
        var state = self
        state.rules = []
        return state
    }
}

struct SandboxFixture {
    let root: String
    var home: String { root + "/home" }
    var workspace: String { home + "/work" }
    var userFolder: String { root + "/user" }
    var controlSocket: String { root + "/c.sock" }
    var daemonSocket: String { root + "/d.sock" }

    init(in parent: String = FileManager.default.temporaryDirectory.path) throws {
        let folder = parent + "/cortland-sb-" + UUID().uuidString.prefix(8)
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        // As Seatbelt sees it: /private/var, not /var.
        let real = try XCTUnwrap(realpath(folder, nil))
        defer { free(real) }
        root = String(cString: real)
        for path in [workspace, userFolder + "/T", home + "/.claude", home + "/.ssh"] { try makeFolder(path) }
        try write("secret\n", to: home + "/.ssh/id_test")
    }

    func remove() { try? FileManager.default.removeItem(atPath: root) }

    func makeFolder(_ path: String) throws {
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    }

    func write(_ text: String, to path: String) throws {
        try makeFolder((path as NSString).deletingLastPathComponent)
        try text.write(toFile: path, atomically: true, encoding: .utf8)
    }

    func read(_ path: String) -> String? { try? String(contentsOfFile: path, encoding: .utf8) }

    func sandbox(_ workspace: String? = nil, network: Bool = true, rw: [String] = [], ro: [String] = [],
                 proxy: Sandbox.ProxyAccess? = nil) -> Sandbox {
        Sandbox(.init(workspaceRoot: workspace ?? self.workspace, allowNetwork: network, extraReadWrite: rw,
                      extraReadOnly: ro, home: home, temporaryDirectory: userFolder + "/T", userFolder: userFolder,
                      controlSocketPath: controlSocket, daemonSocketPath: daemonSocket, proxy: proxy))
    }

    @discardableResult
    func run(_ command: [String], in folder: String? = nil) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command[0])
        process.arguments = Array(command.dropFirst())
        process.currentDirectoryURL = URL(fileURLWithPath: folder ?? workspace)
        process.environment = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": home, "TMPDIR": userFolder + "/T",
            "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_AUTHOR_NAME": "Test", "GIT_AUTHOR_EMAIL": "test@example.invalid",
            "GIT_COMMITTER_NAME": "Test", "GIT_COMMITTER_EMAIL": "test@example.invalid",
        ]
        let pipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    func git(_ arguments: String..., in folder: String? = nil) throws {
        let result = try run(["/usr/bin/git"] + arguments, in: folder)
        XCTAssertEqual(result.status, 0, "git \(arguments): \(result.output)")
    }

    /// A repository with one commit.
    func makeRepository(_ path: String? = nil) throws {
        let path = path ?? workspace
        try makeFolder(path)
        try git("init", "-q", in: path)
        try write("one\n", to: path + "/file.txt")
        try git("add", ".", in: path)
        try git("commit", "-qm", "one", in: path)
    }

    /// A Swift package with one program.
    func makeSwiftPackage(_ path: String) throws {
        try write("""
        // swift-tools-version:5.9
        import PackageDescription
        let package = Package(name: "tiny", targets: [.executableTarget(name: "tiny")])

        """, to: path + "/Package.swift")
        try write("print(\"hi\")\n", to: path + "/Sources/tiny/main.swift")
    }

    /// Adds the repository at `source` to the one in `folder` as a submodule.
    func addSubmodule(_ source: String, _ path: String, in folder: String? = nil) throws {
        try git("-c", "protocol.file.allow=always", "submodule", "--quiet", "add", source, path, in: folder)
    }

    /// A linked worktree of the workspace, beside it.
    func makeWorktree() throws -> String {
        try git("worktree", "add", "-q", home + "/linked", "-b", "linked")
        return home + "/linked"
    }
}

/// The sandbox's policy, its text and `[sandbox]` in config.toml. What the
/// policy does when it's applied is in SandboxLiveTests.
@MainActor
final class SandboxTests: XCTestCase {
    private var fixture: SandboxFixture!

    override func setUp() async throws { fixture = try SandboxFixture() }
    override func tearDown() async throws { fixture.remove() }

    /// The profile's text, once sandbox-exec has compiled it. In a sandbox
    /// already, as in .cortland/test, it can't go on to apply it.
    private func compiled(_ sandbox: Sandbox, line: UInt = #line) throws -> String {
        let result = try fixture.run(["/usr/bin/sandbox-exec", "-p", sandbox.profile, "/usr/bin/true"])
        XCTAssertTrue(result.status == 0 || result.output == "sandbox-exec: sandbox_apply: Operation not permitted\n",
                      result.output + sandbox.profile, line: line)
        return sandbox.profile
    }

    private func mode(_ path: String, _ sandbox: Sandbox) -> Sandbox.Mode? {
        sandbox.describe().first { $0.path == path }?.mode
    }

    func testABrokenProfileIsSeenEvenInASandbox() throws {
        let result = try fixture.run(["/usr/bin/sandbox-exec", "-p", "(version 1)(allow default)(deny nonsense*)", "/usr/bin/true"])
        XCTAssertNotEqual(result.status, 0)
        XCTAssertFalse(result.output.contains("sandbox_apply"), result.output)
    }

    private static let noApps = """
    (deny lsopen)
    (deny mach-lookup (global-name "com.apple.lsd.modifydb"))
    (deny appleevent-send)
    (deny user-preference-write)
    (deny process-exec* (literal "/bin/launchctl") (literal "/usr/bin/shortcuts"))

    """

    /// No app starts from a pane, nor does another program for it, nor from its
    /// checks or a disposable worktree's, whatever its network.
    func testNoProfileStartsApps() throws {
        try fixture.makeRepository()
        let linked = try fixture.makeWorktree()
        for hosts in [nil, ["a.test"]] as [[String]?] {
            for network in [true, false] {
                var config = SandboxConfig()
                config.allowNetwork = network
                config.allowHosts = hosts
                let pane = PaneLaunch.build(PaneLaunch.Request(
                    paneID: UUID().uuidString, shell: "/bin/zsh", startDirectory: fixture.workspace, homeDirectory: fixture.home,
                    baseEnvironment: ["TMPDIR=\(fixture.userFolder)/T"], socketPath: fixture.controlSocket, approvalMode: .ask,
                    approvalModeFilePath: fixture.home + "/approval-mode",
                    sandbox: .init(config: config, daemonSocketPath: fixture.daemonSocket)))
                let checks = try XCTUnwrap(Verify.Confinement.of(
                    root: fixture.workspace, own: pane.sandbox, panes: [], config: config, home: fixture.home,
                    controlSocketPath: fixture.controlSocket, daemonSocketPath: fixture.daemonSocket).get())
                let disposable = try Verify.Confinement.ofWorktree(
                    linked, config: config, home: fixture.home, environment: [:],
                    controlSocketPath: fixture.controlSocket, daemonSocketPath: fixture.daemonSocket).get()
                for profile in [pane.args[1], checks.profile, disposable.profile] {
                    XCTAssertTrue(profile.contains(Self.noApps), profile)
                    XCTAssertFalse(profile.contains("(allow lsopen"), profile)
                }
            }
        }
    }

    func testAPlainRepository() throws {
        try fixture.makeRepository()
        let (home, work) = (fixture.home, fixture.workspace)
        let text = try compiled(fixture.sandbox())
        XCTAssertTrue(text.hasPrefix("""
        (version 1)
        (allow default)
        (allow file-read* (subpath "/"))
        (deny file-write* (subpath "/"))
        (allow file-read* file-write* (subpath "/dev/dtracehelper"))
        (allow file-read* file-write* (subpath "/dev/fd"))
        (allow file-read* file-write* (subpath "/dev/null"))
        (allow file-read* file-write* (subpath "/dev/ptmx"))
        (allow file-read* file-write* (subpath "/dev/tty"))
        (allow file-read* file-write* (subpath "/dev/zero"))
        (allow file-read* file-write* (subpath "/private/tmp"))
        """), text)
        XCTAssertFalse(text.contains("(subpath \"/dev\")"))
        for path in [work, fixture.userFolder, fixture.userFolder + "/T", home + "/.claude",
                     home + "/.gemini", home + "/.pi", home + "/.antigravity", home + "/.cache",
                     home + "/Library/Caches", work + "/.cortland/handoffs"] {
            XCTAssertTrue(text.contains("(allow file-read* file-write* (subpath \"\(path)\"))\n"), path)
        }
        for item in [".git/config", ".git/config.worktree", ".git/hooks", ".git/worktrees", ".mcp.json", ".envrc", ".claude",
                     ".codex", ".gemini", ".agents", ".pi", ".cortland"] {
            XCTAssertTrue(text.contains("(deny file-write* (subpath \"\(work)/\(item)\"))\n"), item)
        }
        for item in [".claude/settings.json", ".claude/hooks",
                     ".codex/config.toml", ".codex/skills", ".gemini/antigravity-cli/settings.json", ".pi/agent/SYSTEM.md"] {
            XCTAssertTrue(text.contains("(deny file-write* (subpath \"\(home)/\(item)\"))\n"), item)
        }
        for item in [".ssh", ".aws", ".gnupg", ".kube", ".netrc", ".config/gh", ".docker", ".password-store",
                     ".git-credentials", ".config/gcloud", ".azure", "Library/Keychains", ".claude.json", ".claude/backups",
                     ".claude/shell-snapshots", ".claude/file-history", ".claude/history.jsonl", ".claude/projects",
                     ".codex", ".gemini/antigravity-cli", ".gemini/antigravity", ".gemini/antigravity-ide",
                     "Library/Application Support/Cortland", "Library/Application Support/Cortland/sandbox-agents", "Library/Application Support/Cortland/sandbox"] {
            XCTAssertTrue(text.contains("(deny file-read* file-write* (subpath \"\(home)/\(item)\"))\n"), item)
        }
        for path in [work, work + "/.git", home + "/.claude", home + "/.cache"] {
            XCTAssertTrue(text.contains("(deny file-write-unlink (literal \"\(path)\"))\n"), path)
        }
        XCTAssertTrue(text.contains("(deny mach-lookup (global-name-regex #\"^com\\.apple\\.(SecurityServer|"), text)
        XCTAssertTrue(text.contains("(deny signal)\n(allow signal (target self) (target same-sandbox) (target children))\n"), text)
        XCTAssertTrue(text.contains(Self.noApps), text)
        XCTAssertFalse(text.contains("(deny network*)"))
        XCTAssertTrue(text.hasSuffix("(deny network-outbound (literal \"\(fixture.daemonSocket)\"))\n"), text)
    }

    func testALinkedWorktree() throws {
        try fixture.makeRepository()
        let linked = try fixture.makeWorktree()
        let common = fixture.workspace + "/.git"
        let sandbox = fixture.sandbox(linked)
        _ = try compiled(sandbox)
        XCTAssertEqual(mode(linked, sandbox), .readWrite)
        XCTAssertEqual(mode(linked + "/.git", sandbox), .readOnly)
        XCTAssertEqual(mode(common, sandbox), .readWrite)
        XCTAssertNil(mode(fixture.workspace, sandbox), "only the main checkout's .git")
        for item in ["config", "config.worktree", "hooks", "worktrees"] {
            XCTAssertEqual(mode(common + "/" + item, sandbox), .readOnly, item)
        }
        XCTAssertEqual(mode(common + "/worktrees/linked", sandbox), .readWrite)
        for item in ["commondir", "gitdir", "config.worktree"] {
            XCTAssertEqual(mode(common + "/worktrees/linked/" + item, sandbox), .readOnly, item)
        }
    }

    /// The .git file is in the workspace, so it may name anything.
    func testAGitFileOpensOnlyAGitDirectory() throws {
        try fixture.write("gitdir: \(fixture.home)/notes\n", to: fixture.workspace + "/.git")
        try fixture.makeFolder(fixture.home + "/notes")
        let sandbox = fixture.sandbox()
        XCTAssertNil(mode(fixture.home + "/notes", sandbox))
        XCTAssertEqual(mode(fixture.workspace + "/.git", sandbox), .readOnly)
    }

    /// The shared git directory only opens if the repository names the workspace back.
    func testAnUnregisteredGitFileOpensNothing() throws {
        try fixture.makeRepository()
        let linked = try fixture.makeWorktree()
        let common = fixture.workspace + "/.git"
        let planted = fixture.home + "/planted"
        for target in [common + "/worktrees/linked", common] {
            try fixture.write("gitdir: \(target)\n", to: planted + "/.git")
            assertOpensNothing(planted, common)
        }
        // Its .git a link to the real worktree's.
        try fixture.run(["/bin/rm", planted + "/.git"])
        try FileManager.default.createSymbolicLink(atPath: planted + "/.git", withDestinationPath: linked + "/.git")
        assertOpensNothing(planted, common)
        // Its own metadata, naming both the repository and itself.
        try fixture.run(["/bin/rm", planted + "/.git"])
        try fixture.write("gitdir: meta\n", to: planted + "/.git")
        try fixture.write(common + "\n", to: planted + "/meta/commondir")
        try fixture.write(planted + "/.git\n", to: planted + "/meta/gitdir")
        assertOpensNothing(planted, common)
        // A worktree whose path has this one's .git and a line break in it.
        for separator in ["\u{2028}", "\n"] {
            let folder = fixture.home + "/other\(separator == "\n" ? 1 : 2)"
            try fixture.makeFolder(folder)
            try fixture.git("worktree", "add", "-q", "--detach", folder + "/.git\(separator)x")
            let gitFile = try XCTUnwrap(fixture.read(folder + "/.git\(separator)x/.git"))
            try fixture.write(gitFile, to: folder + "/.git")
            assertOpensNothing(folder, common)
        }
        // The real one still opens.
        XCTAssertEqual(mode(common, fixture.sandbox(linked)), .readWrite)
    }

    private func assertOpensNothing(_ workspace: String, _ common: String, line: UInt = #line) {
        let sandbox = fixture.sandbox(workspace)
        XCTAssertEqual(sandbox.describe().filter { $0.path.hasPrefix(common) && $0.mode == .readWrite }, [], line: line)
        XCTAssertEqual(mode(workspace, sandbox), .readWrite, line: line)
    }

    /// `git worktree move` updates both sides.
    func testAMovedWorktree() throws {
        try fixture.makeRepository()
        let linked = try fixture.makeWorktree()
        try fixture.git("worktree", "move", linked, fixture.home + "/moved")
        XCTAssertEqual(mode(fixture.workspace + "/.git", fixture.sandbox(fixture.home + "/moved")), .readWrite)
    }

    func testAWorktreeWithRelativePaths() throws {
        try fixture.makeRepository()
        let linked = fixture.home + "/linked"
        try fixture.git("-c", "worktree.useRelativePaths=true", "worktree", "add", "-q", linked, "-b", "linked")
        let common = fixture.workspace + "/.git"
        let pointer = try XCTUnwrap(fixture.read(common + "/worktrees/linked/gitdir"))
        try XCTSkipIf(pointer.hasPrefix("/"), "this git is older than worktree.useRelativePaths")
        XCTAssertEqual(mode(common, fixture.sandbox(linked)), .readWrite)
        let planted = fixture.home + "/planted"
        try fixture.write("gitdir: ../work/.git/worktrees/linked\n", to: planted + "/.git")
        assertOpensNothing(planted, common)
    }

    /// `git sparse-checkout` moves core.worktree to config.worktree.
    func testASubmoduleWithASparseCheckout() throws {
        try fixture.makeRepository()
        try fixture.makeRepository(fixture.home + "/lib")
        try fixture.addSubmodule(fixture.home + "/lib", "lib")
        let submodule = fixture.workspace + "/lib", gitDir = fixture.workspace + "/.git/modules/lib"
        try fixture.git("sparse-checkout", "set", "sub", in: submodule)
        XCTAssertEqual(fixture.read(gitDir + "/config")?.contains("worktree = "), false)
        XCTAssertEqual(fixture.read(gitDir + "/config.worktree")?.contains("worktree = "), true)
        let sandbox = fixture.sandbox(submodule)
        XCTAssertEqual(mode(gitDir, sandbox), .readWrite)
        XCTAssertEqual(mode(gitDir + "/config.worktree", sandbox), .readOnly)
        let planted = fixture.home + "/planted"
        try fixture.write("gitdir: \(gitDir)\n", to: planted + "/.git")
        assertOpensNothing(planted, gitDir)
        // Git reads config.worktree only with the extension on.
        try fixture.git("config", "-f", gitDir + "/config", "extensions.worktreeConfig", "false")
        assertOpensNothing(submodule, gitDir)
    }

    /// Configs that git reads as naming another folder than `lib`, or refuses.
    func testASubmodulesConfigIsReadAsGitReadsIt() throws {
        try fixture.makeRepository()
        try fixture.makeRepository(fixture.home + "/source")
        try fixture.addSubmodule(fixture.home + "/source", "lib")
        let submodule = fixture.workspace + "/lib", gitDir = fixture.workspace + "/.git/modules/lib"
        func git(_ file: String) throws -> String? {
            let result = try fixture.run(["/usr/bin/git", "config", "-f", gitDir + "/" + file, "--get", "core.worktree"])
            return result.status == 0 ? String(result.output.dropLast()) : nil
        }
        let path = "../../../lib"
        for text in ["[core]\nworktree = \(path)\r\n", "[CORE] WorkTree=\"\(path)\" ; \"note\\\n", "[core]\nworktree = ../../../l\\\nib\n",
                     "[core \"x\"]\nworktree = other\n[core]\nbare\nworktree = \(path)",
                     "\u{feff}[core]\nworktree = \(path)\n"] {
            try fixture.write(text, to: gitDir + "/config")
            XCTAssertEqual(try git("config"), path, text)
            XCTAssertEqual(mode(gitDir, fixture.sandbox(submodule)), .readWrite, text)
        }
        for text in ["[core]\nworktree = \(path)\\\nrary\n", "[core]\nworktree = \(path)\u{2028}rary\n", "[core]\nworktree = \(path)\u{a0}\n",
                     "[core]\nworktree = \(path)\u{b}rary\n", "[core]\neditor = x\\\nworktree = \(path)\n", "[core \"x\"]\nworktree = \(path)\n",
                     "[core]\nworktree = \"\(path)\n", "[core]\nworktree = \(path)\\q\n", "[core]\nworktree = \(path)\n!\n"] {
            try fixture.write(text, to: gitDir + "/config")
            XCTAssertNotEqual(try git("config"), path, text)
            assertOpensNothing(submodule, gitDir)
        }
        // Whether it reads config.worktree, which names another folder here.
        try fixture.write("[core]\nworktree = ../../../library\n", to: gitDir + "/config.worktree")
        for value in ["00", "0x0", "0k", "+0", "\"\"", "OFF", "2", "-1", "01", "1k", "tRue", "2g", "08", "k", "maybe", "0x", "-9223372036854775808"] {
            try fixture.write("[core]\nworktree = \(path)\n[extensions]\nworktreeConfig = \(value)\n", to: gitDir + "/config")
            let answer = try fixture.run(["/usr/bin/git", "config", "-f", gitDir + "/config", "--bool", "extensions.worktreeConfig"])
            let off = answer.status == 0 && answer.output == "false\n"
            XCTAssertEqual(mode(gitDir, fixture.sandbox(submodule)), off ? .readWrite : nil, value)
        }
        try fixture.run(["/bin/rm", gitDir + "/config.worktree"])
        // config.worktree comes last, also when the extension has no value or the file is invalid.
        try fixture.write("[core]\nworktree = \(path)\n[extensions]\nworktreeConfig\n", to: gitDir + "/config")
        XCTAssertEqual(mode(gitDir, fixture.sandbox(submodule)), .readWrite)
        for text in ["[core]\nworktree = ../../../library\n", "[core]\nworktree = \"\(path)\n"] {
            try fixture.write(text, to: gitDir + "/config.worktree")
            assertOpensNothing(submodule, gitDir)
        }
    }

    func testASubmodule() throws {
        try fixture.makeRepository()
        try fixture.makeRepository(fixture.home + "/lib")
        // Git quotes the second's path in its config.
        for path in ["libs/one", "odd #1; \"lib\""] {
            try fixture.addSubmodule(fixture.home + "/lib", path)
            let gitDir = fixture.workspace + "/.git/modules/" + path
            let sandbox = fixture.sandbox(fixture.workspace + "/" + path)
            _ = try compiled(sandbox)
            XCTAssertEqual(mode(gitDir, sandbox), .readWrite, path)
            XCTAssertEqual(mode(gitDir + "/config", sandbox), .readOnly, path)
            XCTAssertNil(mode(fixture.workspace + "/.git", sandbox), "only the submodule's own")
        }
        let planted = fixture.home + "/planted"
        try fixture.write("gitdir: \(fixture.workspace)/.git/modules/libs/one\n", to: planted + "/.git")
        assertOpensNothing(planted, fixture.workspace + "/.git")
    }

    func testOnlyItsOwnProxy() throws {
        let proxy = Sandbox.ProxyAccess(port: 50123, name: Sandbox.ProxyAccess.newName())
        XCTAssertNotEqual(proxy.name, Sandbox.ProxyAccess.newName())
        let allowed = ["(allow network-outbound (remote ip \"localhost:50123\"))", "(allow mach-lookup (global-name \"\(proxy.name)\"))"]
        // A proxy never adds to an open network: it takes its place.
        for network in [true, false] {
            let lines = try compiled(fixture.sandbox(network: network, proxy: proxy)).split(separator: "\n").map(String.init)
            let denied = try XCTUnwrap(lines.firstIndex(of: "(deny network*)"))
            XCTAssertEqual(lines[denied - 1], "(deny mach-lookup (global-name-prefix \"app.cortland.proxy.\"))")
            XCTAssertEqual(Array(lines[(denied + 1)...(denied + 2)]), allowed)
            XCTAssertEqual(lines.filter { $0.contains("(remote ip") }.count, 1)
        }
        let offline = try compiled(fixture.sandbox(network: false))
        XCTAssertTrue(offline.contains("(deny mach-lookup (global-name-prefix \"app.cortland.proxy.\"))"))
        XCTAssertFalse(offline.contains("(remote ip"))
        XCTAssertFalse(try compiled(fixture.sandbox()).contains("app.cortland.proxy."))
    }

    func testOffline() throws {
        let text = try compiled(fixture.sandbox(network: false))
        XCTAssertTrue(text.hasSuffix("""
        (deny network*)
        (allow network-outbound (literal "\(fixture.controlSocket)"))
        (deny network-outbound (literal "\(fixture.daemonSocket)"))

        """), text)
    }

    func testSubmodulesAndNestedRepositories() throws {
        try fixture.makeRepository()
        let work = fixture.workspace
        try fixture.write("ref: refs/heads/main\n", to: work + "/.git/modules/libs/one/HEAD")
        try fixture.write("ref: refs/heads/main\n", to: work + "/.git/modules/libs/one/modules/two/HEAD")
        try fixture.write("gitdir: ../../.git/modules/libs/one\n", to: work + "/libs/one/.git")
        try fixture.makeRepository(work + "/vendor/tool")
        let sandbox = fixture.sandbox()
        let text = try compiled(sandbox)
        for item in [".git/modules/libs/one/config", ".git/modules/libs/one/hooks", ".git/modules/libs/one/modules/two/config",
                     "libs/one/.git", "vendor/tool/.git/config", "vendor/tool/.git/hooks"] {
            XCTAssertEqual(mode(work + "/" + item, sandbox), .readOnly, item)
        }
        XCTAssertTrue(text.contains("(deny file-write-unlink (literal \"\(work)/vendor\"))\n"), "moving it would free what's in it")
    }

    /// However deep, and in folders of dependencies and build output too.
    func testNestedRepositoriesAreFoundAnywhere() throws {
        try fixture.makeRepository()
        let work = fixture.workspace
        try fixture.makeRepository(work + "/.build/checkouts/Dep")
        try fixture.makeRepository(work + "/node_modules/a/b/c/d/e/f")
        try fixture.git("clone", "-q", "--bare", work + "/.build/checkouts/Dep", work + "/.build/repositories/Dep-1")
        let sandbox = fixture.sandbox()
        _ = try compiled(sandbox)
        for path in [".build/checkouts/Dep/.git", "node_modules/a/b/c/d/e/f/.git", ".build/repositories/Dep-1"] {
            for item in ["config", "hooks"] { XCTAssertEqual(mode("\(work)/\(path)/\(item)", sandbox), .readOnly, path) }
        }
    }

    /// Three names a bare repository has don't end the search.
    func testTheSearchGoesOnBelowAFolderLikeABareRepository() throws {
        try fixture.makeRepository()
        let work = fixture.workspace
        for name in ["HEAD", "objects", "refs"] { try fixture.write("", to: work + "/odd/" + name) }
        try fixture.makeRepository(work + "/odd/deep/tool")
        XCTAssertEqual(mode(work + "/odd/deep/tool/.git/config", fixture.sandbox()), .readOnly)
        XCTAssertNil(mode(work + "/odd/config", fixture.sandbox()), "not a repository")
    }

    func testALinkedWorktreesOwnSubmodules() throws {
        try fixture.makeRepository()
        let linked = try fixture.makeWorktree()
        let modules = fixture.workspace + "/.git/worktrees/linked/modules"
        try fixture.write("ref: refs/heads/main\n", to: modules + "/libs/one/HEAD")
        let sandbox = fixture.sandbox(linked)
        _ = try compiled(sandbox)
        for item in ["config", "hooks"] { XCTAssertEqual(mode(modules + "/libs/one/" + item, sandbox), .readOnly, item) }
    }

    /// A link to a credential doesn't open it, in the profile or in describe().
    func testALinkIntoACredentialFolderOpensNothing() throws {
        let key = fixture.home + "/.ssh/id_test"
        for item in [".envrc", ".claude"] {
            try FileManager.default.createSymbolicLink(atPath: fixture.workspace + "/" + item, withDestinationPath: key)
        }
        let sandbox = fixture.sandbox()
        XCTAssertNil(mode(key, sandbox))
        XCTAssertFalse(try compiled(sandbox).contains(key))
        XCTAssertEqual(mode(fixture.home + "/.ssh", sandbox), .deny)
        XCTAssertEqual(mode(fixture.workspace + "/.envrc", sandbox), .readOnly, "the link itself")
        XCTAssertNil(mode(key, fixture.sandbox(ro: ["~/.ssh/other"])))
        XCTAssertEqual(mode(key, fixture.sandbox(ro: ["~/.ssh/id_test"])), .readOnly)
        XCTAssertEqual(mode(key, fixture.sandbox(rw: ["~/.ssh"])), .readOnly, "still a project's .envrc")
        // A workspace in one isn't opened either.
        try fixture.makeFolder(fixture.home + "/.aws/work")
        XCTAssertNil(mode(fixture.home + "/.aws/work", fixture.sandbox(fixture.home + "/.aws/work")))
    }

    func testExtras() throws {
        let home = fixture.home
        try fixture.makeFolder(home + "/notes")
        let sandbox = fixture.sandbox(rw: ["~/notes", " ~/.docker ", "relative"], ro: ["~/.ssh", "~/.config", home + "/.aws/config"])
        _ = try compiled(sandbox)
        XCTAssertEqual(mode(home + "/notes", sandbox), .readWrite)
        XCTAssertEqual(mode(home + "/.docker", sandbox), .readWrite)
        XCTAssertEqual(mode(home + "/.ssh", sandbox), .readOnly)
        XCTAssertEqual(mode(home + "/.aws", sandbox), .deny)
        XCTAssertEqual(mode(home + "/.aws/config", sandbox), .readOnly)
        XCTAssertEqual(mode(home + "/.config/gh", sandbox), .deny, "the folder around it isn't it")
        XCTAssertFalse(sandbox.describe().contains { $0.path.contains("relative") })
    }

    /// Each file by itself, there yet or not, and only where its tool would keep it.
    func testSavedLogins() throws {
        let home = fixture.home
        for folder in [".nvm/versions/node/v24", ".local/share/mise/installs/node/24", ".local/share/fnm/node-versions/v24/installation",
                       ".fnm/node-versions/v24/installation", "Library/Application Support/fnm/node-versions/v24/installation",
                       ".volta/tools/image/node/24", ".asdf/installs/nodejs/24", ".local/share/pnpm/nodejs/24", "Library/pnpm/nodejs/24"] {
            try fixture.makeFolder(home + "/" + folder)
            XCTAssertEqual(mode(home + "/" + folder + "/etc/npmrc", fixture.sandbox()), .deny, folder)
        }
        try fixture.makeFolder(home + "/.asdf/installs/rust/1.90")
        // A folder in a login's place isn't one: denying it could deny anything it leads to.
        try fixture.makeFolder(home + "/.config/mise/age.txt")
        let sandbox = fixture.sandbox(rw: ["~/.cargo"], ro: ["~/.config/git/credentials"])
        _ = try compiled(sandbox)
        for file in [".cargo/credentials", ".cargo/credentials.toml", ".config/mise/github_tokens.toml", ".config/mise/gitlab_tokens.toml",
                     ".config/mise/forgejo_tokens.toml", ".asdf/installs/rust/1.90/credentials.toml",
                     ".asdf/installs/rust/1.90/credentials", ".npm-global/etc/npmrc"] {
            XCTAssertEqual(mode(home + "/" + file, sandbox), .deny, file)
        }
        XCTAssertEqual(mode(home + "/.cargo", sandbox), .readWrite)
        XCTAssertEqual(mode(home + "/.config/git/credentials", sandbox), .readOnly)
        XCTAssertNil(mode(home + "/.config/mise/age.txt", sandbox))
    }

    /// Home itself as the workspace would open up all of it.
    func testHomeIsNeverTheWorkspace() throws {
        for path in [fixture.home, fixture.root, "/"] {
            let sandbox = fixture.sandbox(path)
            _ = try compiled(sandbox)
            XCTAssertNotEqual(mode(path, sandbox), .readWrite, path)
        }
    }

    func testPathsAreEscapedAndLinksFollowed() throws {
        let odd = fixture.home + "/a \"b\" \\c (d)"
        try fixture.makeFolder(odd)
        XCTAssertTrue(try compiled(fixture.sandbox(odd)).contains(
            "(allow file-read* file-write* (subpath \"\(fixture.home)/a \\\"b\\\" \\\\c (d)\"))\n"))

        // /var and /tmp are links into /private; so may be a protected file.
        try fixture.write("", to: fixture.home + "/dotfiles/settings.json")
        try FileManager.default.createSymbolicLink(atPath: fixture.home + "/.claude/settings.json",
                                                   withDestinationPath: "../dotfiles/settings.json")
        try FileManager.default.createSymbolicLink(atPath: fixture.home + "/.claude/CLAUDE.md",
                                                   withDestinationPath: "../dotfiles/missing.md")
        XCTAssertTrue(fixture.workspace.hasPrefix("/private/var/"))
        let sandbox = fixture.sandbox(String(fixture.home.dropFirst("/private".count)) + "/dotfiles", rw: ["/tmp/cortland-x"])
        _ = try compiled(sandbox)
        XCTAssertEqual(mode(fixture.home + "/dotfiles", sandbox), .readWrite)
        XCTAssertEqual(mode("/private/tmp/cortland-x", sandbox), .readWrite)
        for item in [".claude/settings.json", ".claude/CLAUDE.md", "dotfiles/settings.json", "dotfiles/missing.md"] {
            XCTAssertEqual(mode(fixture.home + "/" + item, sandbox), .readOnly, item)
        }
    }

    /// $TMPDIR may be unset: the user folder still holds the system's own.
    func testNoTemporaryDirectory() throws {
        // Not the fixture's home: that's in the user folder, which then isn't opened.
        var options = Sandbox.Options(workspaceRoot: "/Users/none/work", home: "/Users/none", temporaryDirectory: "",
                                      controlSocketPath: fixture.controlSocket, daemonSocketPath: fixture.daemonSocket)
        let sandbox = Sandbox(options)
        XCTAssertFalse(try compiled(sandbox).contains("\"\""))
        XCTAssertEqual(mode(Sandbox.userFolder, sandbox), .readWrite)
        XCTAssertTrue(Sandbox.userFolder.hasPrefix("/private/var/folders/"), Sandbox.userFolder)
        options.temporaryDirectory = "/"
        XCTAssertEqual(mode("/", Sandbox(options)), .readOnly)
    }

    func testALinkedHandoffsFolderIsNotOpened() throws {
        try fixture.makeFolder(fixture.workspace + "/.cortland")
        try FileManager.default.createSymbolicLink(atPath: fixture.workspace + "/.cortland/handoffs",
                                                   withDestinationPath: fixture.home + "/Library/LaunchAgents")
        XCTAssertNil(mode(fixture.home + "/Library/LaunchAgents", fixture.sandbox()))
    }

    func testAgentScriptsAreReadOnly() throws {
        try fixture.write("#!/bin/sh\n", to: fixture.home + "/.claude/statusline.sh")
        try fixture.write("{}\n", to: fixture.home + "/.claude/stats-cache.json")
        let sandbox = fixture.sandbox()
        XCTAssertEqual(mode(fixture.home + "/.claude/statusline.sh", sandbox), .readOnly)
        XCTAssertNil(mode(fixture.home + "/.claude/stats-cache.json", sandbox))
    }

    func testDescribeIsPathsAndModes() throws {
        let json = String(decoding: try JSONEncoder().encode(Sandbox.Rule(path: "/x", mode: .deny)), as: UTF8.self)
        XCTAssertTrue(["{\"path\":\"\\/x\",\"mode\":\"deny\"}", "{\"mode\":\"deny\",\"path\":\"\\/x\"}"].contains(json), json)
        let rules = fixture.sandbox().describe()
        XCTAssertEqual(rules.first, .init(path: "/", mode: .readOnly))
        XCTAssertEqual(Set(rules.map(\.path)).count, rules.count, "each path once")
    }

    func testTheEnvironmentKeptInside() {
        let names = ["PATH", "HOME", "TMPDIR", "LC_ALL", "TERM_PROGRAM_VERSION", "CORTLAND_PANE_ID", "CORTLAND_DAEMON_SOCKET",
                     "CORTLAND_DAEMON_BIN", "GITHUB_TOKEN", "ANTHROPIC_API_KEY", "SSH_AUTH_SOCK", "GITHUB_TOKEN", ""]
        XCTAssertEqual(Sandbox.environmentToUnset(names),
                       ["ANTHROPIC_API_KEY", "CORTLAND_DAEMON_BIN", "CORTLAND_DAEMON_SOCKET", "GITHUB_TOKEN", "SSH_AUTH_SOCK"])
        XCTAssertEqual(Sandbox.environmentToUnset(names, keep: ["ANTHROPIC_API_KEY", "CORTLAND_DAEMON_SOCKET"]),
                       ["CORTLAND_DAEMON_BIN", "CORTLAND_DAEMON_SOCKET", "GITHUB_TOKEN", "SSH_AUTH_SOCK"])
    }

    func testCodexGetsACertificateFileThatIsThere() throws {
        let path = try XCTUnwrap(Sandbox.environmentToSet["CODEX_CA_CERTIFICATE"])
        XCTAssertTrue(try XCTUnwrap(fixture.read(path)).contains("BEGIN CERTIFICATE"))
    }

    // MARK: - config.toml

    /// As cortlandd reads the table, and as the app reads the file.
    private func decode(_ text: String, line: UInt = #line) throws -> SandboxConfig {
        let table = try TOMLTable(string: text)
        let app = try XCTUnwrap(TOMLDecoder().decode(Config.self, from: table).sandbox, line: line)
        let daemon = try TOMLDecoder().decode(SandboxConfig.self, from: XCTUnwrap(table["sandbox"]?.table))
        XCTAssertEqual(app, daemon, line: line)
        return app
    }

    func testConfigDefaults() throws {
        let config = try decode("[sandbox]\n")
        XCTAssertEqual(config, SandboxConfig())
        XCTAssertFalse(config.enabled)
        XCTAssertTrue(config.autoApprove)
        XCTAssertTrue(config.allowNetwork)
        XCTAssertNil(config.profiles)
    }

    private let everyKey = """
    [sandbox]
    enabled = true
    auto_approve = false
    allow_network = false
    extra_rw = ["~/notes"]
    extra_ro = ["~/.ssh"]
    env = ["ANTHROPIC_API_KEY"]
    allow_hosts = ["a.test"]

    [[sandbox.profile]]
    path = "~/Repos/site"
    extra_rw = ["~/a"]
    extra_ro = ["~/b"]
    env = ["NETLIFY_AUTH_TOKEN"]
    allow_network = false
    allow_hosts = []

    [[sandbox.profile]]
    path = "~/Repos/other"

    """

    func testConfigKeys() throws {
        let config = try decode(everyKey)
        XCTAssertTrue(config.enabled)
        XCTAssertFalse(config.autoApprove)
        XCTAssertFalse(config.allowNetwork)
        XCTAssertEqual(config.extraReadWrite, ["~/notes"])
        XCTAssertEqual(config.extraReadOnly, ["~/.ssh"])
        XCTAssertEqual(config.env, ["ANTHROPIC_API_KEY"])
        XCTAssertEqual(config.allowHosts, ["a.test"])
        XCTAssertEqual(config.profiles, [
            .init(path: "~/Repos/site", extraReadWrite: ["~/a"], extraReadOnly: ["~/b"], env: ["NETLIFY_AUTH_TOKEN"], allowNetwork: false,
                  allowHosts: []),
            .init(path: "~/Repos/other"),
        ])
    }

    func testHostListsLimitAndCombine() throws {
        func hosts(_ text: String) throws -> [String]? { try decode("[sandbox]\n" + text).allowHosts }
        XCTAssertNil(try hosts(""), "any host")
        XCTAssertEqual(try hosts("allow_hosts = []"), [])
        XCTAssertEqual(try hosts(#"allow_hosts = [" a.test ", "b.test:8443", "a.test", "", 3]"#), ["a.test", "b.test:8443"])
        XCTAssertEqual(try hosts(#"allow_hosts = "a.test""#), ["a.test"])
        XCTAssertEqual(try hosts("allow_hosts = true"), [], "never more than was meant")

        typealias Profile = SandboxConfig.Profile
        var config = SandboxConfig()
        XCTAssertNil(config.hosts(with: nil))
        XCTAssertNil(config.hosts(with: Profile(path: "/p")))
        XCTAssertEqual(config.hosts(with: Profile(path: "/p", allowHosts: ["p.test"])), ["p.test"], "the whole list")
        config.allowHosts = ["a.test", "b.test"]
        XCTAssertEqual(config.hosts(with: Profile(path: "/p")), ["a.test", "b.test"])
        XCTAssertEqual(config.hosts(with: Profile(path: "/p", allowHosts: ["p.test", "a.test"])), ["a.test", "b.test", "p.test"])
        XCTAssertEqual(config.hosts(with: Profile(path: "/p", allowHosts: [])), ["a.test", "b.test"])

        XCTAssertEqual(AllowedHosts.atMost(nil, ["a.test"]), ["a.test"])
        XCTAssertEqual(AllowedHosts.atMost(["x.a.test"], ["*.a.test"]), ["x.a.test"])
        XCTAssertEqual(AllowedHosts.atMost(["x.a.test", "b.test"], ["*.a.test"]), ["*.a.test"])
        XCTAssertEqual(AllowedHosts.atMost(["a.test"], []), [])
    }

    func testAWrongTypeLeavesOnlyThatKeyOut() throws {
        let config = try decode("[sandbox]\nenabled = \"yes\"\nallow_network = false\nextra_rw = [\"~/a\", 3]\nprofile = 4\n")
        XCTAssertFalse(config.enabled)
        XCTAssertFalse(config.allowNetwork)
        XCTAssertEqual(config.extraReadWrite, ["~/a"])
        XCTAssertNil(config.profiles)
    }

    /// Saving another setting leaves the table as it was written.
    func testSavingKeepsTheTable() throws {
        let path = fixture.root + "/config.toml"
        try fixture.write("[cursor]\nblink = true\n\n" + everyKey, to: path)
        var config = Config.load(from: path)
        config.cursor.blink = false
        config.save(to: path)
        XCTAssertEqual(fixture.read(path), "[cursor]\nblink = false\n\n" + everyKey)
    }

    func testTheDefaultConfigHasTheTableCommentedOut() throws {
        let path = fixture.root + "/new.toml"
        _ = Config.load(from: path)
        let text = try XCTUnwrap(fixture.read(path))
        XCTAssertNil(try TOMLTable(string: text)["sandbox"])
        let start = try XCTUnwrap(text.range(of: "# [sandbox]\n# Experimental"))
        let end = try XCTUnwrap(text.range(of: "\n\n", range: start.upperBound..<text.endIndex))
        // Uncommented, its settings are the defaults, an example list of hosts and one example profile.
        let settings = text[start.lowerBound..<end.lowerBound].split(separator: "\n").map { $0.dropFirst(2) }
            .filter { $0.hasPrefix("[") || $0.contains(" = ") }.joined(separator: "\n")
        var expected = SandboxConfig()
        expected.allowHosts = ["api.anthropic.com", "platform.claude.com"]
        expected.profiles = [.init(path: "~/Repos/site", extraReadOnly: ["~/Repos/shared-assets"], env: ["NETLIFY_AUTH_TOKEN"])]
        XCTAssertEqual(try decode(settings), expected)
    }

    /// A disposable worktree's checks: it's the workspace, and the
    /// repository's git data stays read-only even when the config opens it.
    func testADisposableWorktreesChecksOnlyReadItsRepository() throws {
        try fixture.makeRepository()
        let dir = try fixture.makeWorktree(), common = fixture.workspace + "/.git"
        var config = SandboxConfig()
        config.extraReadWrite = ["~/notes", common, common + "/worktrees/linked"]
        config.allowNetwork = false
        func confinement(_ dir: String) -> Result<Verify.Confinement, QueueError> {
            Verify.Confinement.ofWorktree(dir, config: config, home: fixture.home, environment: ["TMPDIR": fixture.userFolder + "/T"],
                                          controlSocketPath: fixture.controlSocket, daemonSocketPath: fixture.daemonSocket)
        }
        let made = try confinement(dir).get()
        let modes = Dictionary(uniqueKeysWithValues: made.rules.map { ($0.path, $0.mode) })
        XCTAssertEqual(modes[dir], .readWrite)
        XCTAssertEqual(modes[dir + "/.git"], .readOnly)
        XCTAssertEqual(modes[fixture.home + "/notes"], .readWrite)
        XCTAssertEqual(modes[fixture.userFolder + "/T"], .readWrite)
        XCTAssertEqual(modes[common], .readOnly)
        XCTAssertEqual(made.rules.filter { $0.path.hasPrefix(common) && $0.mode == .readWrite }.map(\.path), [])
        XCTAssertTrue(made.profile.contains("(deny network*)"))
        // Limited to listed hosts, they run once they have a proxy.
        config.allowNetwork = true
        XCTAssertFalse(try confinement(dir).get().profile.contains("(deny network*)"))
        config.profiles = [.init(path: fixture.workspace, allowHosts: ["a.test"])]
        XCTAssertTrue(try confinement(dir).get().profile.contains("localhost:CORTLAND_PROXY_PORT"))
        // Not a linked worktree: nothing says what to protect.
        guard case .failure = confinement(fixture.workspace) else { return XCTFail("it made one") }
    }
}
