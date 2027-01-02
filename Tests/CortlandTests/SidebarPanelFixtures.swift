import Cocoa
import XCTest
@testable import Cortland
@testable import CortlandTelemetryCore

/// The sidebar panels with something in them, each in a window of its own that
/// is never shown, for tests that measure their text.
@MainActor
final class SidebarPanelFixtures {
    let folder: URL
    private var keep: [AnyObject] = []

    init() throws {
        folder = URL(fileURLWithPath: NSTemporaryDirectory()).resolvingSymlinksInPath()
            .appendingPathComponent("sidebar-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    func close() {
        // Folder scans and reloads the panels still have queued.
        RunLoop.main.run(until: Date() + 0.2)
        VerifyModel.shared = nil
        PullRequestModel.shared = nil
        keep = []
        try? FileManager.default.removeItem(at: folder)
    }

    func host(_ vc: NSViewController, width: CGFloat = 320, height: CGFloat) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentViewController = vc
        window.setContentSize(NSSize(width: width, height: height))
        keep.append(window)
        // Each panel settles once it has its content.
        vc.view.layoutSubtreeIfNeeded()
    }

    func settle(_ view: NSView) {
        for _ in 0..<5 {
            view.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date() + 0.02)
        }
    }

    @discardableResult
    func wait(_ timeout: TimeInterval = 10, _ condition: () -> Bool) -> Bool {
        let deadline = Date() + timeout
        while !condition() && Date() < deadline { RunLoop.main.run(until: Date() + 0.02) }
        return condition()
    }

    static func all<T: NSView>(_ view: NSView, _ type: T.Type) -> [T] {
        ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { all($0, type) }
    }

    /// The label or button that says `text`.
    static func font(_ view: NSView, _ text: String) -> NSFont? {
        if let label = all(view, NSTextField.self).first(where: { $0.stringValue == text && !$0.isHiddenOrHasHiddenAncestor }) {
            return label.font
        }
        return all(view, NSButton.self).first { $0.title == text && !$0.isHiddenOrHasHiddenAncestor }?.font
    }

    /// The filled menu of a right click on `row`, or below the rows when nil.
    static func rightClick(_ table: NSTableView, row: Int?) throws -> NSMenu? {
        let rect = table.rect(ofRow: row ?? table.numberOfRows - 1)
        let point = NSPoint(x: rect.midX, y: row == nil ? rect.maxY + 20 : rect.midY)
        let event = try XCTUnwrap(NSEvent.mouseEvent(
            with: .rightMouseDown, location: table.convert(point, to: nil), modifierFlags: [], timestamp: 0,
            windowNumber: table.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        let menu = table.menu(for: event)
        if let menu { menu.delegate?.menuNeedsUpdate?(menu) }
        return menu
    }

    static func press(_ keyCode: UInt16, in view: NSView) throws {
        let characters = [36: "\r", 76: "\u{3}", 125: "\u{F701}", 126: "\u{F700}"][keyCode] ?? ""
        view.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: keyCode > 120 ? [.function, .numericPad] : [], timestamp: 0,
            windowNumber: view.window?.windowNumber ?? 0, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode)))
    }

    /// Writes `view` to cortland-files-and-search/`name`.png in the temporary folder.
    static func picture(_ view: NSView, _ name: String) throws {
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.effectiveAppearance.performAsCurrentDrawingAppearance { view.cacheDisplay(in: view.bounds, to: rep) }
        let shots = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cortland-files-and-search")
        try FileManager.default.createDirectory(at: shots, withIntermediateDirectories: true)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: shots.appendingPathComponent("\(name).png"))
    }

    // MARK: - Files and Search

    func files() throws -> FileTreeViewController {
        let root = folder.appendingPathComponent("\(UUID().uuidString)/files")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Sources"), withIntermediateDirectories: true)
        for name in ["Package.swift", "README.md", "typography.json"] {
            try "alpha\n".write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        let vc = FileTreeViewController()
        host(vc, height: 300)
        vc.loadFileTree(for: root.path)
        XCTAssertTrue(wait { Self.font(vc.view, "Package.swift") != nil })
        settle(vc.view)
        return vc
    }

    func search() throws -> SearchPanelViewController {
        let root = folder.appendingPathComponent("\(UUID().uuidString)/search")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try "let alpha = 1\nprint(alpha)\n".write(to: root.appendingPathComponent("main.swift"), atomically: true, encoding: .utf8)
        let vc = SearchPanelViewController()
        host(vc, height: 300)
        vc.updateWorkingDirectory(root.path)
        let field = try XCTUnwrap(Self.all(vc.view, NSSearchField.self).first)
        field.stringValue = "alpha"
        field.sendAction(field.action, to: field.target)
        XCTAssertTrue(wait { Self.font(vc.view, "main.swift") != nil })
        settle(vc.view)
        return vc
    }

    // MARK: - Agents

    private final class Inbox: AgentDashboardDelegate {
        let tab: TabModel
        init(_ tab: TabModel) { self.tab = tab }
        func agentDashboardTabs(_ dashboard: AgentDashboardViewController) -> [TabModel] { [tab] }
        func agentDashboard(_ dashboard: AgentDashboardViewController, didSelectPane paneID: UUID) {}
        func agentDashboard(_ dashboard: AgentDashboardViewController, didRequestTurnChangesIn repositoryPath: String,
                            followingPane paneID: UUID, focusedFilePath: String?) {}
    }

    /// A lead with a worker that asks it something, and an agent at work.
    func agents() -> AgentDashboardViewController {
        let tab = TabModel(createInitialPane: false)
        let lead = PaneModel(), worker = PaneModel(), other = PaneModel()
        [lead, worker, other].forEach(tab.addPane)
        lead.name = "Sidebar lead"
        lead.currentDirectory = "/r/cortland"
        lead.gitBranch = "main"
        lead.agentState = .working
        worker.gitBranch = "queue/q1-sidebar-text"
        worker.agentState = .ready
        other.name = "Release notes"
        other.currentDirectory = "/r/site"
        other.gitBranch = "notes"
        other.agentState = .working
        tab.task = TabTaskSummary(id: "t1abc", title: "Sidebar text", leadPane: lead.id, workers: [
            .init(id: "t1abc.1", role: "impl", status: "asked", tone: .waiting, paneID: worker.id,
                  lastReply: "Should the rows grow with the text?"),
        ])
        tab.paneTelemetries = [lead, worker, other].map {
            PaneTelemetry(paneID: $0.id, usage: TranscriptUsage(model: "claude-opus-5-5", inputTokens: 40_000, outputTokens: 9_000,
                                                                 userPrompts: 6, contextTokens: 90_000), costUSD: 1.25)
        }
        let inbox = Inbox(tab)
        keep.append(inbox)
        let vc = AgentDashboardViewController()
        vc.delegate = inbox
        host(vc, height: 480)
        vc.reload()
        settle(vc.view)
        return vc
    }

    // MARK: - Changes

    /// The PR's one check, which failed.
    static let failedBuild = #"{"__typename":"CheckRun","name":"build","workflowName":"CI","status":"COMPLETED","conclusion":"FAILURE","detailsUrl":"https://github.com/o/r/actions/runs/111/job/1","startedAt":"2026-01-01T00:00:00Z"}"#

    /// Answers gh; git runs.
    nonisolated private final class FakeGh: ProcessRunning, @unchecked Sendable {
        let prChecks: String
        init(prChecks: String) { self.prChecks = prChecks }

        func run(executableURL: URL, arguments: [String], currentDirectoryURL: URL?, environment: [String: String]?) throws -> ProcessResult {
            try run(executableURL: executableURL, arguments: arguments, currentDirectoryURL: currentDirectoryURL,
                    environment: environment, timeout: 30)
        }

        func run(executableURL: URL, arguments: [String], currentDirectoryURL: URL?, environment: [String: String]?,
                 timeout: TimeInterval) throws -> ProcessResult {
            guard executableURL.lastPathComponent == "gh" else {
                return try ProcessRunner.shared.run(executableURL: executableURL, arguments: arguments,
                                                    currentDirectoryURL: currentDirectoryURL, environment: environment, timeout: timeout)
            }
            var out = ""
            switch arguments.prefix(2).joined(separator: " ") {
            case "auth status": out = "Logged in"
            case "repo view": out = #"{"url":"https://github.com/o/r","nameWithOwner":"o/r","defaultBranchRef":{"name":"main"}}"#
            case "pr view":
                out = ##"{"number":7,"url":"https://github.com/o/r/pull/7","state":"OPEN","isDraft":false,"title":"Size the sidebar","baseRefName":"main","headRefName":"feature","reviewDecision":"","statusCheckRollup":[\##(prChecks)]}"##
            default: break
            }
            return ProcessResult(terminationStatus: 0, stdout: out, stderr: "")
        }
    }

    private func git(_ args: [String], in path: String) throws {
        let result = try ProcessRunner.shared.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/git"),
            arguments: ["-c", "user.name=Test", "-c", "user.email=test@example.com"] + args,
            currentDirectoryURL: URL(fileURLWithPath: path), environment: nil, timeout: 30)
        XCTAssertEqual(result.terminationStatus, 0, result.stderr)
    }

    /// A branch with a commit, changed and new files, a second worktree, a PR
    /// whose build failed (or with `prChecks`, as gh's JSON), and checks of
    /// which one failed.
    func changes(prChecks: String = SidebarPanelFixtures.failedBuild) throws -> ChangesPanelViewController {
        let base = folder.path + "/changes-\(UUID().uuidString)"
        let root = base + "/repo"
        try FileManager.default.createDirectory(atPath: root + "/src", withIntermediateDirectories: true)
        try git(["init", "-q", "-b", "main"], in: root)
        try "one\n".write(toFile: root + "/src/a.txt", atomically: true, encoding: .utf8)
        try git(["add", "."], in: root)
        try git(["commit", "-qm", "first"], in: root)
        try git(["worktree", "add", "-q", "-b", "other", base + "/other"], in: root)
        try git(["checkout", "-q", "-b", "feature"], in: root)
        try "two\n".write(toFile: root + "/src/b.txt", atomically: true, encoding: .utf8)
        try git(["add", "."], in: root)
        try git(["commit", "-qm", "second"], in: root)
        try "changed\n".write(toFile: root + "/src/a.txt", atomically: true, encoding: .utf8)
        try "new\n".write(toFile: root + "/notes.md", atomically: true, encoding: .utf8)

        let checks = VerifyModel(trustPath: folder.path + "/trust.json")
        let table = VerifyConfig(commands: [.named(name: "lint", run: "true"), .named(name: "tests", run: "echo broken; exit 1")])
        checks.environment = VerifyModel.Environment(globalTable: { table })
        let pr = PullRequestModel(client: GitHubPR.Client(runner: FakeGh(prChecks: prChecks), ghPath: { "/fake/gh" }, searchPath: { "/usr/bin:/bin" }))
        VerifyModel.shared = checks
        PullRequestModel.shared = pr
        keep += [checks, pr]
        checks.run(root)
        XCTAssertTrue(wait(20) { checks.state(for: root).status == .done })

        let vc = ChangesPanelViewController()
        host(vc, height: 900)
        vc.gitStatusModel.showRepository(root)
        vc.worktreeModel.refresh(directory: root)
        XCTAssertTrue(wait { vc.gitStatusModel.currentBranch == "feature" && vc.worktreeModel.worktrees.count == 2 })
        pr.setRepository(root: root, branch: "feature")
        pr.setPanelVisible(true)
        XCTAssertTrue(wait { pr.state == .pullRequest })
        XCTAssertTrue(wait { Self.font(vc.view, "a.txt  src") != nil })
        RunLoop.main.run(until: Date() + 0.3)
        settle(vc.view)
        return vc
    }

    // MARK: - Queue

    /// A review card, a track and a loose draft.
    func queue(inTab: Bool = false) -> QueuePanelViewController {
        let list: [String: Any] = ["ok": true, "result": [
            "root": "/r/repo", "errors": [], "proposals": [],
            "items": [
                ["id": "q1", "state": "review", "title": "Size the sidebar text", "verdict": "accept", "verdict_text": "Looks right.",
                 "checks": "pass", "branch": "queue/q1"],
                ["id": "q2", "state": "done", "title": "Read the setting", "stack": "s1"],
                ["id": "q3", "state": "draft", "title": "Scale the rows", "stack": "s1"],
                ["id": "q4", "state": "draft", "title": "Loose draft"],
            ],
            "stacks": [["id": "s1", "title": "Sidebar", "items": ["q2", "q3"]]],
        ] as [String: Any]]
        let status: [String: Any] = ["ok": true, "result": ["running": true, "sandboxed": true, "gh": true, "busy": 1, "max_running": 4]]
        nonisolated(unsafe) let replies = ["queue_list": list, "queue_status": status]
        let model = QueuePanelModel(send: { request, reply in
            reply(replies[request["action"] as? String ?? ""] ?? ["ok": false, "error": "no reply"])
        }, observeEvents: false)
        model.debounce = 0
        let vc = QueuePanelViewController(model: model, inTab: inTab)
        host(vc, width: inTab ? 1000 : 320, height: 800)
        model.follow(directory: "/r/repo", paneId: "")
        model.refresh()
        settle(vc.view)
        return vc
    }
}
