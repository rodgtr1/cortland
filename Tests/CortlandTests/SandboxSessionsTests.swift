import XCTest
@testable import CortlandCore

/// Which conversations are a pane's, and how the ones it begins are put in place.
/// What a pane then sees is in SandboxLiveTests.
final class SandboxSessionsTests: XCTestCase {
    private typealias Agent = SandboxSessions.Agent
    private var fixture: SandboxFixture!
    private var home: String { fixture.home }
    private var app: String { fixture.home + "/w/app" }
    private var workspace: SandboxSessions.Workspace { .init(home: home, root: app, workingDirectory: app) }

    override func setUpWithError() throws {
        fixture = try SandboxFixture()
        for folder in [app + "/deep", home + "/.pi/agent"] { try fixture.makeFolder(folder) }
    }

    override func tearDownWithError() throws { fixture.remove() }

    private func talk(_ cwd: String, _ text: String = "hi") -> String { "{\"cwd\":\"\(cwd)\",\"text\":\"\(text)\"}\n" }

    /// The real place of a conversation begun in `cwd`.
    private func real(_ agent: Agent, _ cwd: String, _ file: String) -> String {
        home + "/" + agent.store + "/" + agent.name(cwd) + "/" + file
    }

    /// A pane's own folder, as the pane would find it.
    private func pane(_ workspace: SandboxSessions.Workspace? = nil) throws -> (folder: String, rules: [Sandbox.Rule]) {
        let w = workspace ?? self.workspace
        let (sandbox, notice) = Sandbox.forPane(
            .init(workspaceRoot: w.root, home: home, temporaryDirectory: fixture.userFolder + "/T", userFolder: fixture.userFolder,
                  controlSocketPath: "", daemonSocketPath: "", workingDirectory: w.workingDirectory),
            workspace: w.root, directory: w.workingDirectory, usesAgy: false)
        XCTAssertNil(notice)
        return (try XCTUnwrap(Sandbox.claudeFolder(in: sandbox.describe())), sandbox.describe())
    }

    private func isThere(_ path: String) -> Bool { (try? FileManager.default.attributesOfItem(atPath: path)) != nil }
    private func inode(_ path: String) throws -> Int {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: path)[.systemFileNumber] as? Int)
    }

    /// Checked against Claude Code 2.1.358 (the accents, long and composed names) and Pi 1.6.0.
    func testFolderNames() {
        XCTAssertEqual(Agent.claude.name("/w/app/a_b.c d/\u{fc}n\u{ef}"), "-w-app-a-b-c-d--n-")
        XCTAssertEqual(Agent.claude.name("/w/u\u{308}n"), "-w--n", "composed first")
        XCTAssertEqual(Agent.claude.name("/" + String(repeating: "x", count: 199)).count, 200)
        let long = "/tmp/claude-1000/s/150807591022/scratchpad/lab/home/w/" + String(repeating: "x", count: 120) + "/"
            + String(repeating: "y", count: 120)
        XCTAssertEqual(Agent.claude.name(long).count, 207)
        XCTAssertTrue(Agent.claude.name(long).hasSuffix("yyy-uigkhi"))
        XCTAssertEqual(Agent.pi.name("/w/app/a_b.c d/\u{fc}n"), "--w-app-a_b.c d-\u{fc}n--")
        XCTAssertEqual(Agent.pi.name("/w/x:y"), "--w-x-y--")
    }

    /// Begun where the pane had no folder: the same file is in the real place,
    /// unless that could be another project's.
    func testAConversationIsPutInPlace() throws {
        let pane = try pane()
        for agent in Agent.allCases {
            let own = pane.folder + "/" + agent.store + "/" + agent.name(app + "/deep")
            try fixture.write(talk(app + "/deep"), to: own + "/one.jsonl")
            try fixture.write("result", to: own + "/one/tool-results/1.txt")
            XCTAssertEqual(Sandbox.realTranscript(own + "/one.jsonl", in: pane.rules), real(agent, app + "/deep", "one.jsonl"))
            XCTAssertEqual(try inode(own + "/one.jsonl"), try inode(real(agent, app + "/deep", "one.jsonl")))
            XCTAssertEqual(fixture.read(real(agent, app + "/deep", "one/tool-results/1.txt")), "result")
            // In a folder that's linked, it's there from the start.
            let linked = pane.folder + "/" + agent.store + "/" + agent.name(app) + "/new.jsonl"
            XCTAssertEqual(Sandbox.realTranscript(linked, in: pane.rules), real(agent, app, "new.jsonl"))
        }
        XCTAssertEqual(Sandbox.realTranscript("/elsewhere/a.jsonl", in: pane.rules), "/elsewhere/a.jsonl")

        // app-old has the name of app/old, and is another project's; so is a
        // conversation that says it began elsewhere. The root's folder takes both.
        try fixture.makeFolder(app + "-old")
        let store = pane.folder + "/.claude/projects/"
        try fixture.write(talk(app + "/old"), to: store + Agent.claude.name(app + "/old") + "/mixed.jsonl")
        try fixture.write(talk(home + "/other"), to: store + Agent.claude.name(home + "/other") + "/planted.jsonl")
        // One that doesn't say yet waits for the pane to end.
        try fixture.write("{}\n", to: store + Agent.claude.name(app + "/later") + "/quiet.jsonl")
        XCTAssertEqual(Sandbox.realTranscript(store + Agent.claude.name(app + "/later") + "/quiet.jsonl", in: pane.rules),
                       store + Agent.claude.name(app + "/later") + "/quiet.jsonl")
        XCTAssertFalse(isThere(real(.claude, app, "quiet.jsonl")))
        Sandbox.removeClaudeFolder(in: pane.rules)
        for file in ["mixed.jsonl", "planted.jsonl", "quiet.jsonl"] { XCTAssertTrue(isThere(real(.claude, app, file)), file) }
        XCTAssertFalse(isThere(real(.claude, app + "-old", "mixed.jsonl")))
        XCTAssertFalse(isThere(real(.claude, home + "/other", "planted.jsonl")))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: Sandbox.claudeFolders(home: home)), [])
    }

    /// Never over another file: the pane's folder stays then, without its copy of ~/.claude.json.
    func testNothingIsReplaced() throws {
        try fixture.write("{}", to: home + "/.claude.json")
        try fixture.makeFolder(app + "-old")
        try fixture.write(talk(app, "FIRST"), to: real(.claude, app, "same.jsonl"))
        let pane = try pane()
        let own = pane.folder + "/.claude/projects/" + Agent.claude.name(app + "/old") + "/same.jsonl"
        try fixture.write(talk(app + "/old", "SECOND"), to: own)
        XCTAssertTrue(isThere(pane.folder + "/.claude/.claude.json"))
        Sandbox.removeClaudeFolder(in: pane.rules)
        XCTAssertEqual(fixture.read(real(.claude, app, "same.jsonl")), talk(app, "FIRST"))
        XCTAssertEqual(fixture.read(own), talk(app + "/old", "SECOND"))
        XCTAssertFalse(isThere(pane.folder + "/.claude/.claude.json"))
    }

    /// What a pane left behind is put in place when the next one starts, which has it too.
    func testConversationsLeftBehindArePutInPlace() throws {
        let left = try pane()
        let own = left.folder + "/.claude/projects/" + Agent.claude.name(app + "/deep")
        for agent in Agent.allCases {
            try fixture.write(talk(app + "/deep"), to: left.folder + "/" + agent.store + "/" + agent.name(app + "/deep") + "/left.jsonl")
        }
        let next = try pane()
        for agent in Agent.allCases {
            let folder = "/" + agent.store + "/" + agent.name(app + "/deep")
            XCTAssertTrue(isThere(home + folder + "/left.jsonl"))
            XCTAssertEqual(fixture.read(next.folder + folder + "/left.jsonl"), talk(app + "/deep"), "through its own folder")
            XCTAssertTrue(next.rules.contains(.init(path: home + folder, mode: .readWrite)), "and its rules allow it")
        }
        XCTAssertTrue(isThere(left.folder), "it may still run")
        try fixture.write(talk(app + "/deep"), to: own + "/last.jsonl")
        try FileManager.default.setAttributes([.creationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: left.folder)
        _ = try pane()
        XCTAssertTrue(isThere(real(.claude, app + "/deep", "last.jsonl")))
        XCTAssertFalse(isThere(left.folder))
    }

    /// The first conversation ever, before there's a ~/.claude or ~/.pi, and Pi's first login.
    func testTheFirstConversationIsKept() throws {
        for folder in ["/.claude", "/.pi"] { try FileManager.default.removeItem(atPath: home + folder) }
        let pane = try pane(), second = try self.pane()
        XCTAssertFalse(isThere(home + "/.pi"), "Cortland takes that for Pi being installed")
        for agent in Agent.allCases {
            try fixture.write(talk(app), to: pane.folder + "/" + agent.store + "/" + agent.name(app) + "/first.jsonl")
        }
        XCTAssertNil(Sandbox.claudeEnvironment(in: pane.rules)["CLAUDE_SECURESTORAGE_CONFIG_DIR"], "it can't be made there")
        for login in ["/.pi/agent/auth.json", "/.claude/.credentials.json"] {
            try fixture.write("LOGIN", to: pane.folder + login)
            try fixture.write("ANOTHER", to: second.folder + login)
        }
        let prompt = "{\"display\":\"FIRST\",\"project\":\"\(app)\"}\n"
        try fixture.write(prompt, to: pane.folder + "/.claude/history.jsonl")
        try fixture.write("ANOTHER\n", to: second.folder + "/.claude/history.jsonl")
        Sandbox.removeClaudeFolder(in: pane.rules)
        for agent in Agent.allCases { XCTAssertEqual(fixture.read(real(agent, app, "first.jsonl")), talk(app)) }
        Sandbox.removeClaudeFolder(in: second.rules)
        for login in ["/.pi/agent/auth.json", "/.claude/.credentials.json"] {
            XCTAssertEqual(fixture.read(home + login), "LOGIN", "never replaced")
        }
        XCTAssertEqual(fixture.read(home + "/.claude/history.jsonl"), prompt, "never replaced")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: Sandbox.claudeFolders(home: home)), [])
    }

    /// A pane where nothing was typed leaves no ~/.claude, and one whose prompts
    /// are another name for a file of someone's isn't taken for them.
    func testPromptsAreTakenOnlyWhenTyped() throws {
        try FileManager.default.removeItem(atPath: home + "/.claude")
        Sandbox.removeClaudeFolder(in: try pane().rules)
        XCTAssertFalse(isThere(home + "/.claude"))

        let notes = home + "/notes.txt"
        try fixture.write("NOT PROMPTS\n", to: notes)
        let pane = try pane(), copy = pane.folder + "/.claude/history.jsonl"
        try FileManager.default.removeItem(atPath: copy)
        try FileManager.default.linkItem(atPath: notes, toPath: copy)
        Sandbox.removeClaudeFolder(in: pane.rules)
        XCTAssertFalse(isThere(home + "/.claude/history.jsonl"))
    }

    /// A linked worktree's first pane, before there's a ~/.claude: Claude Code's memory
    /// of the main checkout goes there, and nothing else of the pane's does.
    func testAWorktreesFirstMemoryGoesWithTheMainCheckout() throws {
        try FileManager.default.removeItem(atPath: home + "/.claude")
        try fixture.makeRepository()
        let tree = try fixture.makeWorktree(), main = Agent.claude.name(fixture.workspace)
        let w = SandboxSessions.Workspace(home: home, root: tree, workingDirectory: tree, mainCheckout: fixture.workspace)
        let files = FileManager.default

        let pane = try pane(w)
        let own = pane.folder + "/.claude/projects/" + main
        try fixture.write("REMEMBERED\n", to: own + "/memory/MEMORY.md")
        try fixture.write(talk(tree), to: own + "/stray.jsonl")
        Sandbox.removeClaudeFolder(in: pane.rules)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: home + "/.claude/projects/" + main), ["memory"])
        XCTAssertEqual(fixture.read(home + "/.claude/projects/" + main + "/memory/MEMORY.md"), "REMEMBERED\n")
        XCTAssertEqual(fixture.read(real(.claude, tree, "stray.jsonl")), talk(tree), "the rest, as before")
        XCTAssertFalse(isThere(real(.claude, tree, "memory")))

        // A link of the pane's in place of the memory, or in it, leads nowhere.
        try fixture.write("PRIVATE\n", to: home + "/private/notes.md")
        for (path, target) in [("/memory", home + "/private"), ("/memory/notes.md", home + "/private/notes.md")] {
            try files.removeItem(atPath: home + "/.claude")
            let pane = try self.pane(w)
            let own = pane.folder + "/.claude/projects/" + main
            try fixture.makeFolder((own + path as NSString).deletingLastPathComponent)
            try files.createSymbolicLink(atPath: own + path, withDestinationPath: target)
            Sandbox.removeClaudeFolder(in: pane.rules)
            XCTAssertFalse(isThere(home + "/.claude/projects/" + main + "/memory/notes.md"), path)
            XCTAssertFalse(isThere(real(.claude, tree, "memory")), path)
            XCTAssertFalse(SandboxSessions.isLink(home + "/.claude/projects/" + main + "/memory"), path)
        }
    }

    /// A link the sandbox made leads nowhere from here, whichever folder it's in place of.
    func testALinkIsNeverFollowed() throws {
        let other = home + "/.claude/projects/" + Agent.claude.name(home + "/other")
        try fixture.write(talk(home + "/other", "SECRET"), to: other + "/secret.jsonl")
        let files = FileManager.default
        let deep = Agent.claude.name(app + "/deep")

        var pane = try pane()
        let own = pane.folder + "/.claude/projects/" + deep
        try fixture.write(talk(app + "/deep"), to: own + "/mine.jsonl")
        try files.createSymbolicLink(atPath: own + "/folder", withDestinationPath: other)
        try files.createSymbolicLink(atPath: own + "/file.jsonl", withDestinationPath: other + "/secret.jsonl")
        Sandbox.removeClaudeFolder(in: pane.rules)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: home + "/.claude/projects/" + deep), ["mine.jsonl"])

        // In place of the folder for one directory, for all, and for Claude Code.
        for (path, target) in [("/.claude/projects/" + deep, other), ("/.claude/projects", home + "/.claude/projects"),
                               ("/.claude", home + "/.claude")] {
            pane = try self.pane()
            try? files.removeItem(atPath: pane.folder + path)
            try files.createSymbolicLink(atPath: pane.folder + path, withDestinationPath: target)
            Sandbox.removeClaudeFolder(in: pane.rules)
            XCTAssertFalse(isThere(real(.claude, app, "secret.jsonl")), path)
            XCTAssertFalse(isThere(real(.claude, app + "/deep", "secret.jsonl")), path)
            XCTAssertTrue(isThere(other + "/secret.jsonl"), path)
        }
    }

    /// Nor one swapped in for a conversation just as that is put in place.
    func testASwappedConversationIsNeverLinked() throws {
        try fixture.write("PRIVATE\n", to: home + "/private/key")
        let pane = try pane()
        let own = pane.folder + "/.claude/projects/" + Agent.claude.name(app + "/deep")
        try fixture.write(talk(app + "/deep"), to: own + "/keep.jsonl")
        try fixture.write(talk(app + "/deep"), to: own + "/talk.jsonl")
        try FileManager.default.createSymbolicLink(atPath: pane.folder + "/link", withDestinationPath: home + "/private/key")
        let target = real(.claude, app + "/deep", "talk.jsonl"), link = pane.folder + "/link"

        let stop = DispatchSemaphore(value: 0), stopped = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            while stop.wait(timeout: .now()) == .timedOut { renamex_np(link, own + "/talk.jsonl", UInt32(RENAME_SWAP)) }
            stopped.signal()
        }
        var linked = 0
        for _ in 0..<500 {
            _ = SandboxSessions.publish(pane.folder, workspace: workspace, closing: true)
            var info = stat()
            guard lstat(target, &info) == 0 else { continue }
            linked += 1
            if info.st_mode & S_IFMT != S_IFREG { XCTFail("a link in the real folder"); break }
            unlink(target)
        }
        stop.signal()
        stopped.wait()
        XCTAssertGreaterThan(linked, 0)
    }

    /// Opening a named pipe waits until something writes to it, so none is.
    func testANamedPipeIsSkipped() throws {
        func fill(_ folder: String, _ file: String, _ cwd: String) throws {
            try fixture.write(talk(cwd), to: folder + "/" + file)
            XCTAssertEqual(mkfifo(folder + "/a.jsonl", 0o600), 0)
        }
        for agent in Agent.allCases {
            for cwd in [app, app + "/deep"] { try fill(home + "/" + agent.store + "/" + agent.name(cwd), "before.jsonl", cwd) }
        }
        let workspace = workspace
        try returns {
            let stores = SandboxSessions.stores(workspace)
            XCTAssertEqual(stores.map(\.folders.count), [2, 2])
            XCTAssertFalse(stores.flatMap(\.foreign).contains { $0.hasSuffix("before.jsonl") })
        }
        // A folder the pane made, beside the ones linked at its start.
        let pane = try pane(), made = app + "/made"
        for agent in Agent.allCases { try fill(pane.folder + "/" + agent.store + "/" + agent.name(made), "own.jsonl", made) }
        try returns { Sandbox.removeClaudeFolder(in: pane.rules) }
        for agent in Agent.allCases {
            XCTAssertEqual(fixture.read(real(agent, made, "own.jsonl")), talk(made))
            XCTAssertFalse(isThere(real(agent, made, "a.jsonl")))
        }
        XCTAssertFalse(isThere(pane.folder))
    }

    private func returns(_ work: @escaping @Sendable () -> Void) throws {
        let done = expectation(description: "not held up")
        Thread.detachNewThread {
            work()
            done.fulfill()
        }
        wait(for: [done], timeout: 20)
    }

    // MARK: - Prompt history

    private func prompt(_ project: String, _ text: String = "hello") -> String { "{\"display\":\"\(text)\",\"project\":\"\(project)\"}\n" }

    func testPromptHistoryIsReadOnlyFromARegularFile() throws {
        let history = home + "/.claude/history.jsonl", elsewhere = home + "/dotfiles/history.jsonl"
        let mine = prompt(app) + prompt(app + "/deep")
        try fixture.write(prompt(home + "/w/other") + mine + prompt(app + "-old"), to: history)
        let workspace = workspace
        func copied() throws -> String {
            nonisolated(unsafe) var out = Data()
            try returns { out = SandboxSessions.prompts(workspace) }
            return String(decoding: out, as: UTF8.self)
        }
        XCTAssertEqual(try copied(), mine)
        XCTAssertEqual(fixture.read(try pane().folder + "/.claude/history.jsonl"), mine)

        let files = FileManager.default
        try fixture.makeFolder(home + "/dotfiles")
        try files.moveItem(atPath: history, toPath: elsewhere)
        try files.createSymbolicLink(atPath: history, withDestinationPath: elsewhere)
        XCTAssertEqual(try copied(), mine, "the person's own link")
        try files.removeItem(atPath: history)
        XCTAssertEqual(mkfifo(history, 0o600), 0)
        XCTAssertEqual(try copied(), "")
        try files.removeItem(atPath: history)
        XCTAssertEqual(try copied(), "")
        XCTAssertEqual(fixture.read(try pane().folder + "/.claude/history.jsonl"), "")
    }

    func testPromptHistoryIsReadWithinLimits() throws {
        let history = home + "/.claude/history.jsonl"
        func copied() -> String { String(decoding: SandboxSessions.prompts(workspace), as: UTF8.self) }
        // Around a line past the limit, and a last one without a line break.
        try fixture.write(prompt(app, "first") + prompt(app, String(repeating: "x", count: 9 << 20)) + prompt(app, "last").dropLast(),
                          to: history)
        XCTAssertTrue(copied() == prompt(app, "first") + prompt(app, "last"))
        // Past the limit for the whole file, the newest are kept.
        try fixture.write(prompt(app, "first"), to: history)
        let file = try XCTUnwrap(FileHandle(forWritingAtPath: history))
        try file.truncate(atOffset: 2 << 30)
        try file.seekToEnd()
        try file.write(contentsOf: Data(("\n" + prompt(app, "newest")).utf8))
        try file.close()
        let started = Date()
        XCTAssertTrue(copied() == prompt(app, "newest"))
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
    }
}
