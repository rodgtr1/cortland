import CortlandCore
import XCTest
@testable import Cortland

/// Two zero-coverage pieces of session restore: the `validatedRestoredDirectory`
/// guard (which stops a tampered/stale session.json from launching a pane at an
/// arbitrary path) and the `SessionState` Codable graph that save/load persists.
@MainActor
final class SessionRestoreTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sk-session-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: - validatedRestoredDirectory

    func testNilPathIsRejected() {
        XCTAssertNil(TabController.validatedRestoredDirectory(nil))
    }

    func testEmptyPathIsRejected() {
        XCTAssertNil(TabController.validatedRestoredDirectory(""))
    }

    func testRelativePathIsRejected() {
        XCTAssertNil(TabController.validatedRestoredDirectory("relative/dir"),
                     "restore must only trust absolute paths")
    }

    func testNonexistentAbsolutePathIsRejected() {
        let missing = tempDir.appendingPathComponent("does-not-exist-\(UUID().uuidString)").path
        XCTAssertNil(TabController.validatedRestoredDirectory(missing))
    }

    func testExistingFileIsRejected() throws {
        let file = tempDir.appendingPathComponent("a-file.txt")
        try Data("hi".utf8).write(to: file)
        XCTAssertNil(TabController.validatedRestoredDirectory(file.path),
                     "a regular file is not a valid working directory")
    }

    func testExistingDirectoryIsAccepted() {
        XCTAssertEqual(TabController.validatedRestoredDirectory(tempDir.path), tempDir.path)
    }

    // MARK: - SessionState Codable graph

    private func roundTrip(_ state: SessionState) throws -> SessionState {
        let data = try JSONEncoder().encode(state)
        return try JSONDecoder().decode(SessionState.self, from: data)
    }

    func testASandboxedPaneIsSavedAsOne() throws {
        let sandbox = PaneLaunch.SandboxState(root: "/tmp/repo", allowNetwork: false, gitConfigProtected: true,
                                              rules: [Sandbox.Rule(path: "/", mode: .readOnly)])
        let state = SessionState(tabs: [SessionTabState(
            panes: [SessionPaneState(type: "terminal", cwd: "/tmp", url: nil, sandbox: sandbox),
                    SessionPaneState(type: "terminal", cwd: "/tmp", url: nil)],
            activePaneIndex: 0, customTitle: nil
        )], activeTabIndex: 0)
        XCTAssertEqual(try roundTrip(state).tabs[0].panes.map(\.sandbox), [sandbox, nil])
        // Saved before its rules were.
        let old = try JSONDecoder().decode(PaneLaunch.SandboxState.self, from: Data(
            #"{"root":"/tmp/repo","allowNetwork":false,"gitConfigProtected":true}"#.utf8))
        XCTAssertEqual(old, sandbox.withoutRules)
        // A new shell in its place is as confined; any other's is as [sandbox] says.
        let choice = PaneSandboxChoice(running: sandbox)
        XCTAssertEqual(choice.sandboxed, true)
        XCTAssertEqual(choice.allowNetwork, false)
        XCTAssertNil(PaneSandboxChoice(running: nil).sandboxed)
    }

    func testFullSessionRoundTrips() throws {
        let state = SessionState(
            tabs: [
                SessionTabState(
                    panes: [
                        SessionPaneState(type: "terminal", cwd: "/tmp", url: nil),
                        SessionPaneState(type: "terminal", cwd: "/var", url: nil),
                    ],
                    activePaneIndex: 1,
                    customTitle: "work"
                ),
                SessionTabState(panes: [SessionPaneState(type: "terminal", cwd: nil, url: nil)],
                                activePaneIndex: 0, customTitle: nil),
            ],
            activeTabIndex: 1
        )
        XCTAssertEqual(try roundTrip(state), state)
    }

    func testEmptyTabsRoundTrips() throws {
        // load() rejects an empty-tabs session; the graph itself must still encode.
        let state = SessionState(tabs: [], activeTabIndex: 0)
        let restored = try roundTrip(state)
        XCTAssertEqual(restored, state)
        XCTAssertTrue(restored.tabs.isEmpty)
    }

    func testMissingCustomTitleDecodesAsNil() throws {
        let json = """
        {"tabs":[{"panes":[{"type":"terminal","cwd":"/tmp"}],"activePaneIndex":0}],"activeTabIndex":0}
        """
        let state = try JSONDecoder().decode(SessionState.self, from: Data(json.utf8))
        XCTAssertNil(state.tabs[0].customTitle)
        XCTAssertNil(state.tabs[0].panes[0].url)
        XCTAssertEqual(state.tabs[0].panes[0].cwd, "/tmp")
    }

    func testNestedTreeRoundTrips() throws {
        let tree = PaneLayout.split(.row, children: [
            .pane("a"), .split(.column, children: [.pane("b"), .pane("c")], sizes: [0.25, 0.75])
        ], sizes: [0.7, 0.3])
        let panes = ["a", "b", "c"].map { SessionPaneState(type: "terminal", cwd: "/tmp", url: nil, id: $0) }
        let state = SessionState(
            tabs: [SessionTabState(panes: panes, activePaneIndex: 2, customTitle: "work", tree: tree)], activeTabIndex: 0
        )
        XCTAssertEqual(try roundTrip(state), state)
        let file = tempDir.appendingPathComponent("session.json")
        SessionStore.save(state, to: file)
        XCTAssertEqual(SessionStore.load(from: file), state)
    }

    func testATerminalAndAnEditorRoundTrip() throws {
        let tree = PaneLayout.split(.row, children: [.pane("a"), .pane("b")], sizes: [0.6, 0.4])
        let state = SessionState(tabs: [SessionTabState(
            panes: [SessionPaneState(type: "terminal", cwd: "/tmp", url: nil, id: "a"),
                    SessionPaneState(type: "editor", cwd: nil, url: "/tmp/notes.md", id: "b")],
            activePaneIndex: 1, customTitle: nil, tree: tree
        )], activeTabIndex: 0)
        let file = tempDir.appendingPathComponent("session.json")
        SessionStore.save(state, to: file)
        let tab = try XCTUnwrap(SessionStore.load(from: file)?.tabs.first)
        XCTAssertEqual(tab.panes.map(\.type), ["terminal", "editor"])
        XCTAssertEqual(tab.panes.map(\.url), [nil, "/tmp/notes.md"])
        XCTAssertEqual(tab.panes.map(\.id), ["a", "b"])
        XCTAssertEqual(tab.activePaneIndex, 1)
        XCTAssertEqual(tab.tree, tree)
    }

    func testPanesThatCannotBeReopenedAreSkipped() throws {
        let file = tempDir.appendingPathComponent("session.json")
        let json = """
        {"tabs":[{"panes":[{"type":"hologram","id":"x"},{"type":"terminal","cwd":"/tmp","id":"a"},
        {"type":"editor","id":"y"},{"type":"editor","url":"/tmp/notes.md","id":"b"}],
        "activePaneIndex":3,"customTitle":"work","tree":{"split":"row","sizes":[0.2,0.4,0.4],"children":[{"pane":"x"},
        {"split":"column","sizes":[0.5,0.5],"children":[{"pane":"a"},{"pane":"y"}]},{"pane":"b"}]}},
        {"panes":[{"type":"hologram","id":"z"}],"activePaneIndex":0}],"activeTabIndex":1}
        """
        try Data(json.utf8).write(to: file)
        let state = try XCTUnwrap(SessionStore.load(from: file))
        XCTAssertEqual(state.tabs[0].panes.map(\.id), ["a", "b"])
        XCTAssertEqual(state.tabs[0].activePaneIndex, 1)
        XCTAssertEqual(state.tabs[0].customTitle, "work")
        XCTAssertEqual(state.tabs[0].tree, .split(.row, children: [.pane("a"), .pane("b")], sizes: [0.5, 0.5]))
        XCTAssertEqual(state.tabs[1].panes, [], "kept empty, so activeTabIndex still counts it")
        XCTAssertEqual(state.activeTabIndex, 1)
    }

    func testSavedActivePaneIndexCountsAnActiveEditor() {
        // terminal, changes, editor
        XCTAssertEqual(TabController.savedActivePaneIndex(kept: [true, false, true], activePaneIndex: 2), 1)
        // An editor alone.
        XCTAssertEqual(TabController.savedActivePaneIndex(kept: [true], activePaneIndex: 0), 0)
    }

    func testMalformedTreeCostsOnlyTheTree() throws {
        let file = tempDir.appendingPathComponent("session.json")
        for tree in [
            "null", "7", "[]", "{}", #"{"pane":""}"#, #"{"pane":3}"#, #"{"split":"diagonal","children":[{"pane":"a"},{"pane":"b"}]}"#,
            #"{"split":"row"}"#, #"{"split":"row","children":[{"pane":"a"}],"sizes":[1]}"#,
            #"{"split":"row","children":[{"pane":"a"},{"pane":"a"}],"sizes":[0.5,0.5]}"#,
            #"{"split":"row","children":[{"pane":"a"},{"pane":"b"}],"sizes":"even"}"#,
            #"{"split":"row","children":[{"pane":"a"},{"pane":"b"}],"sizes":[1e999,1]}"#
        ] {
            let json = """
            {"tabs":[{"panes":[{"type":"terminal","cwd":"/tmp","id":"a"},{"type":"terminal","id":"b"}],
            "activePaneIndex":1,"customTitle":"work","tree":\(tree)}],"activeTabIndex":0}
            """
            try Data(json.utf8).write(to: file)
            let tab = try XCTUnwrap(SessionStore.load(from: file)?.tabs.first, tree)
            XCTAssertNil(tab.tree, tree)
            XCTAssertEqual(tab.panes.map(\.id), ["a", "b"])
            XCTAssertEqual(tab.activePaneIndex, 1)
            XCTAssertEqual(tab.customTitle, "work")
        }
    }

    func testMissingRequiredKeyFailsToDecode() {
        // activeTabIndex is required; a session.json missing it must not silently
        // decode to a bogus default.
        let json = """
        {"tabs":[]}
        """
        XCTAssertThrowsError(try JSONDecoder().decode(SessionState.self, from: Data(json.utf8)))
    }

    func testEquatableDistinguishesActiveIndex() {
        // saveSession dedupes writes via `state != lastSavedSession`, so equality
        // must be sensitive to the active index.
        let tabs = [SessionTabState(panes: [SessionPaneState(type: "terminal", cwd: "/tmp", url: nil)],
                                    activePaneIndex: 0, customTitle: nil)]
        XCTAssertNotEqual(SessionState(tabs: tabs, activeTabIndex: 0),
                          SessionState(tabs: tabs, activeTabIndex: 1))
    }
}
