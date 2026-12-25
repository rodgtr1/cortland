import XCTest
import AppKit
import CortlandTelemetryCore
@testable import Cortland

/// Pane names and short ids: the naming rules, the resolver, and the control
/// socket verbs that use them. The resolver cases mirror Cortland for Linux's
/// tests so the two apps answer the same request the same way.
@MainActor
final class PaneNamesTests: XCTestCase {
    // MARK: - Naming rules

    func testNormalizedTrimsAndRejectsWhatCantBeAName() {
        XCTAssertEqual(try PaneNames.normalized("  reviewer ").get(), "reviewer")
        // Empty clears, and is not an error.
        XCTAssertEqual(try PaneNames.normalized("   ").get(), "")
        XCTAssertEqual(PaneNames.normalized(String(repeating: "x", count: 65)), .failure(.tooLong))
        XCTAssertEqual(try PaneNames.normalized(String(repeating: "x", count: 64)).get(), String(repeating: "x", count: 64))
        XCTAssertEqual(PaneNames.normalized("a\nb"), .failure(.controlCharacters))
        XCTAssertEqual(PaneNames.normalized("a\u{200B}b"), .failure(.controlCharacters))
        XCTAssertEqual(PaneNames.normalized("0b6f3c1e-2d4a-4e8b-9f3a-5c7d1e2f3a4b"), .failure(.looksLikeID))
        // Nothing a short id could be.
        XCTAssertEqual(PaneNames.normalized("482"), .failure(.looksLikeShortID))
        XCTAssertEqual(PaneNames.normalized("#482"), .failure(.looksLikeShortID))
        XCTAssertEqual(PaneNames.normalized("#f3a"), .failure(.looksLikeShortID))
        XCTAssertEqual(try PaneNames.normalized("48").get(), "48")
        XCTAssertEqual(try PaneNames.normalized("bed").get(), "bed")
    }

    // MARK: - Short ids

    func testShortIDsAreThreeCharactersUnlessTwoIDsEndTheSameWay() {
        let a = "0b6f3c1e-2d4a-4e8b-9f3a-5c7d1e2f3482"
        let b = "1b6f3c1e-2d4a-4e8b-9f3a-5c7d1e2f3917"
        let c = "2b6f3c1e-2d4a-4e8b-9f3a-5c7d1e2f1917"
        XCTAssertEqual(PaneNames.shortID(a, allIDs: [a, b]), "482")
        XCTAssertEqual(PaneNames.shortID(a.uppercased(), allIDs: [a, b]), "482")
        XCTAssertEqual(PaneNames.shortID(b, allIDs: [a, b, c]), "3917")
        XCTAssertEqual(PaneNames.shortID(c, allIDs: [a, b, c]), "1917")
        XCTAssertEqual(PaneNames.shortID(a, allIDs: [a, b, c]), "482")
    }

    func testNewPaneIDsEndInThreeDigitsNoTakenIDEndsWith() {
        var taken = ["0b6f3c1e-2d4a-4e8b-9f3a-5c7d1e2f3482", "1b6f3c1e-2d4a-4e8b-9f3a-5c7d1e2f3917"]
        for _ in 0..<200 {
            let id = PaneNames.newPaneID(taken: taken).uuidString.lowercased()
            let tail = String(id.suffix(3))
            XCTAssertTrue(tail.allSatisfy(\.isNumber), id)
            XCTAssertFalse(taken.contains { $0.hasSuffix(tail) }, id)
            XCTAssertEqual(PaneNames.shortID(id, allIDs: taken + [id]), tail)
            taken.append(id)
        }
    }

    func testNewPanesGetUniqueThreeDigitShortIDs() {
        let panes = (0..<20).map { _ in PaneModel() }
        let shortIDs = panes.map(\.shortID)
        XCTAssertEqual(Set(shortIDs).count, shortIDs.count)
        XCTAssertTrue(shortIDs.allSatisfy { $0.count == 3 && $0.allSatisfy(\.isNumber) }, "\(shortIDs)")
    }

    func testRestoredIDIsKeptUnlessALivePaneHasIt() {
        let saved = UUID()
        let restored = PaneModel(id: saved)
        XCTAssertEqual(restored.id, saved)
        let duplicate = PaneModel(id: saved)
        XCTAssertNotEqual(duplicate.id, saved)
    }

    // MARK: - Resolving

    func testResolvesShortIDs() {
        let a = "0b6f3c1e-2d4a-4e8b-9f3a-5c7d1e2f3482"
        let b = "1b6f3c1e-2d4a-4e8b-9f3a-5c7d1e2f3bed"
        let c = "2b6f3c1e-2d4a-4e8b-9f3a-5c7d1e2f3917"
        let panes = [
            PaneNames.Pane(id: a, name: "", tabID: "t1", tabTitle: "api"),
            PaneNames.Pane(id: b, name: "reviewer", tabID: "t2", tabTitle: "proj"),
            PaneNames.Pane(id: c, name: "bed", tabID: "t2", tabTitle: "proj"),
        ]
        XCTAssertEqual(try PaneNames.resolve("482", in: panes).get(), a)
        XCTAssertEqual(try PaneNames.resolve("#482", in: panes).get(), a)
        XCTAssertEqual(try PaneNames.resolve(" #BED ", in: panes).get(), b)
        XCTAssertTrue(failure(PaneNames.resolve("#999", in: panes)).contains("short id #999"))
        // "bed" is b's short id and c's name: no guessing.
        XCTAssertTrue(failure(PaneNames.resolve("bed", in: panes)).contains("#bed"))
        // A split tab's error lists short ids.
        let split = failure(PaneNames.resolve("proj", in: panes))
        XCTAssertTrue(split.contains("reviewer (#bed)"), split)
        XCTAssertTrue(split.contains("bed (#917)"), split)
    }

    func testResolveUsesTheGivenIDSet() {
        // A closing pane still alive shares a's tail. The UI counts it, so
        // resolve must too: a's short id is "3482", not "482".
        let a = "0b6f3c1e-2d4a-4e8b-9f3a-5c7d1e2f3482"
        let closing = "1b6f3c1e-2d4a-4e8b-9f3a-5c7d1e2f4482"
        let panes = [PaneNames.Pane(id: a, name: "", tabID: "t1", tabTitle: "api")]
        let all = [a, closing]
        XCTAssertEqual(PaneNames.shortID(a, allIDs: all), "3482")
        XCTAssertEqual(try PaneNames.resolve("#3482", in: panes, allIDs: all).get(), a)
        XCTAssertTrue(failure(PaneNames.resolve("#482", in: panes, allIDs: all)).contains("short id #482"))
    }

    func testPaneShortIDMatchesTheStaticOne() {
        let pane = PaneModel()
        XCTAssertEqual(pane.shortID, PaneModel.shortID(for: pane.id))
        XCTAssertEqual(pane.shortID, PaneNames.shortID(pane.id.uuidString, allIDs: PaneModel.liveIDs))
    }

    func testResolvesNamesAndSinglePaneTabTitles() {
        let a = "0b6f3c1e-2d4a-4e8b-9f3a-5c7d1e2f3a4b"
        let b = "1b6f3c1e-2d4a-4e8b-9f3a-5c7d1e2f3a4b"
        let c = "2b6f3c1e-2d4a-4e8b-9f3a-5c7d1e2f3a4b"
        let d = "3b6f3c1e-2d4a-4e8b-9f3a-5c7d1e2f3a4b"
        // Tab "api" has one pane; tab "proj (main)" is split into a named
        // worker and an unnamed shell; "dup" is two single-pane tabs.
        let panes = [
            PaneNames.Pane(id: a, name: "", tabID: "t1", tabTitle: "api"),
            PaneNames.Pane(id: b, name: "reviewer", tabID: "t2", tabTitle: "proj (main)"),
            PaneNames.Pane(id: c, name: "", tabID: "t2", tabTitle: "proj (main)"),
            PaneNames.Pane(id: d, name: "", tabID: "t3", tabTitle: "dup"),
            PaneNames.Pane(id: "4b6f3c1e-2d4a-4e8b-9f3a-5c7d1e2f3a4b", name: "", tabID: "t4", tabTitle: "dup"),
        ]
        XCTAssertEqual(try PaneNames.resolve(b.uppercased(), in: panes).get(), b)
        XCTAssertEqual(failure(PaneNames.resolve("ffffffff-2d4a-4e8b-9f3a-5c7d1e2f3a4b", in: panes)), "Pane not found")
        XCTAssertEqual(try PaneNames.resolve("Reviewer", in: panes).get(), b)
        XCTAssertEqual(try PaneNames.resolve("API", in: panes).get(), a)
        let split = failure(PaneNames.resolve("proj (main)", in: panes))
        XCTAssertTrue(split.contains("has 2 panes"), split)
        // These ids share every character but the first, so their short ids
        // run the full length.
        XCTAssertTrue(split.contains("reviewer (#1b6f3c1e"), split)
        XCTAssertTrue(split.contains("#2b6f3c1e"), split)
        XCTAssertTrue(failure(PaneNames.resolve("dup", in: panes)).contains("Several tabs"))
        XCTAssertTrue(failure(PaneNames.resolve("nothing", in: panes)).contains("No pane or tab named"))
        // A name beats a tab title that happens to match.
        var shadowed = panes
        shadowed[2].name = "api"
        XCTAssertEqual(try PaneNames.resolve("api", in: shadowed).get(), c)
    }

    // MARK: - Parsing

    func testPaneVerbsTakeAReferenceInPlaceOfAnID() throws {
        let read = try decode(##"{"action":"pane_read","pane_id":"#482"}"##)
        guard case let .paneRead(ref, _, _, _, _) = IPCCommandType.from(read) else { return XCTFail("Expected paneRead") }
        XCTAssertEqual(ref, .reference("#482"))

        let split = try decode(#"{"action":"pane_split","pane_id":"lead","direction":"right","name":"tests"}"#)
        guard case let .paneSplit(splitRef, _, _, _, _, _, name, _, _, _) = IPCCommandType.from(split) else {
            return XCTFail("Expected paneSplit")
        }
        XCTAssertEqual(splitRef, .reference("lead"))
        XCTAssertEqual(name, "tests")

        let rename = try decode(#"{"action":"pane_rename","pane_id":"482","name":"reviewer"}"#)
        guard case let .paneRename(renameRef, newName) = IPCCommandType.from(rename) else {
            return XCTFail("Expected paneRename")
        }
        XCTAssertEqual(renameRef, .reference("482"))
        XCTAssertEqual(newName, "reviewer")

        XCTAssertNil(IPCCommandType.from(try decode(#"{"action":"pane_rename","pane_id":"482"}"#)), "a rename needs a name")
        XCTAssertNil(IPCCommandType.from(try decode(#"{"action":"pane_focus","pane_id":"  "}"#)))
    }

    func testHookReportsStillTakeIDsOnly() throws {
        XCTAssertNil(IPCCommandType.from(try decode(#"{"action":"agent_status","pane_id":"482","status":"busy"}"#)))
    }

    // MARK: - Over the socket

    private final class FakeHost: AutomationHost {
        var tabs: [TabModel]
        let controller = PaneSplitController(config: Config())
        init(tabs: [TabModel]) { self.tabs = tabs }
        var automationTabs: [TabModel] { tabs }
        var activeAutomationTabID: UUID? { tabs.first?.id }
        var telemetryRates: [String: TelemetryRate] { [:] }
        func automationSplitController(forTab tabID: UUID) -> PaneSplitController? { controller }
        func automationCreateNewTab(workingDirectory: String?) -> Bool { false }
        func automationOpenFile(_ url: URL) {}
        func automationSetActiveTabAgentState(_ state: AgentState) {}
        var shouldAutoApproveEdits: Bool { false }
        var approvalConfig: ApprovalConfig { ApprovalConfig() }
        var automationWindow: NSWindow? { nil }
        func workingDirectory(forPane paneID: UUID?) -> String? { nil }
    }

    private final class ResponseBox: @unchecked Sendable {
        var response: IPCResponse?
    }

    private func send(_ command: IPCCommandType, to coordinator: AutomationCoordinator) -> IPCResponse? {
        let box = ResponseBox()
        coordinator.ipcServer(IPCServer.shared, didReceiveCommand: command, onClientDisconnect: { _ in }) {
            box.response = $0
        }
        return box.response
    }

    func testRenameThenAddressByNameAndShortID() throws {
        let api = TabModel()
        api.title = "api"
        let split = TabModel()
        split.title = "proj"
        split.addPane(PaneModel())
        let host = FakeHost(tabs: [api, split])
        let coordinator = AutomationCoordinator(host: host)
        let worker = split.panes[1]

        let renamed = try XCTUnwrap(send(.paneRename(paneID: .reference("#\(worker.shortID)"), name: " reviewer "), to: coordinator))
        XCTAssertTrue(renamed.ok, renamed.error ?? "")
        XCTAssertEqual(worker.name, "reviewer")
        XCTAssertEqual(renamed.result?.pane?.name, "reviewer")
        XCTAssertEqual(renamed.result?.pane?.shortID, worker.shortID)
        XCTAssertEqual(renamed.result?.pane?.tab, "proj")

        let current = try XCTUnwrap(send(.paneCurrent(paneID: .reference("REVIEWER")), to: coordinator))
        XCTAssertEqual(current.result?.pane?.paneID, worker.id.uuidString.lowercased())
        let byTab = try XCTUnwrap(send(.paneCurrent(paneID: .reference("api")), to: coordinator))
        XCTAssertEqual(byTab.result?.pane?.paneID, api.panes[0].id.uuidString.lowercased())

        // Names are unique across the window.
        let taken = try XCTUnwrap(send(.paneRename(paneID: .id(api.panes[0].id), name: "Reviewer"), to: coordinator))
        XCTAssertFalse(taken.ok)
        XCTAssertEqual(taken.error, "Another pane is already named \"Reviewer\"")
        XCTAssertNil(api.panes[0].name)

        // An empty name clears it.
        let cleared = try XCTUnwrap(send(.paneRename(paneID: .reference("reviewer"), name: ""), to: coordinator))
        XCTAssertTrue(cleared.ok)
        XCTAssertNil(worker.name)
        XCTAssertNil(cleared.result?.pane?.name)

        let missing = try XCTUnwrap(send(.paneFocus(paneID: .reference("nobody")), to: coordinator))
        XCTAssertEqual(missing.error, "No pane or tab named \"nobody\"")
    }

    func testPaneListCarriesShortIDsNamesAndTabs() throws {
        let tab = TabModel()
        tab.title = "api"
        tab.panes[0].name = "lead"
        let host = FakeHost(tabs: [tab])  // the coordinator holds it weakly
        let coordinator = AutomationCoordinator(host: host)
        let pane = try XCTUnwrap(send(.paneList, to: coordinator)?.result?.panes?.first)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(pane)) as? [String: Any]
        )
        XCTAssertEqual(object["short_id"] as? String, tab.panes[0].shortID)
        XCTAssertEqual(object["name"] as? String, "lead")
        XCTAssertEqual(object["tab"] as? String, "api")

        tab.panes[0].name = nil
        let unnamed = try XCTUnwrap(send(.paneList, to: coordinator)?.result?.panes?.first)
        let unnamedObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(unnamed)) as? [String: Any]
        )
        XCTAssertNil(unnamedObject["name"], "an unnamed pane leaves name out")
    }

    func testARoleThatIsALivePaneShortIDIsNotAFreeName() throws {
        // task_spawn names a worker pane after its role only when nameError
        // passes; "bed" is free and well-formed, but it's this pane's short id.
        let tab = TabModel()
        let restored = PaneModel(id: UUID(uuidString: "0b6f3c1e-2d4a-4e8b-9f3a-5c7d1e2f3bed")!)
        tab.addPane(restored)
        let host = FakeHost(tabs: [tab])
        let coordinator = AutomationCoordinator(host: host)
        XCTAssertEqual(restored.shortID, "bed")
        XCTAssertNil(PaneNames.holder(of: "bed", in: coordinator.paneDirectory()))
        XCTAssertNotNil(coordinator.nameError("bed", except: nil))
        XCTAssertNil(coordinator.nameError("reviewer", except: nil))
    }

    func testSplitRefusesABadNameBeforeSplitting() throws {
        let tab = TabModel()
        tab.panes[0].name = "lead"
        let host = FakeHost(tabs: [tab])
        let coordinator = AutomationCoordinator(host: host)
        let response = try XCTUnwrap(send(.paneSplit(
            paneID: .reference("lead"), direction: .horizontal, cwd: nil, command: nil,
            focus: false, worktree: nil, name: "LEAD"
        ), to: coordinator))
        XCTAssertFalse(response.ok)
        XCTAssertEqual(response.error, "Another pane is already named \"LEAD\"")
        XCTAssertEqual(tab.panes.count, 1)
    }

    // MARK: - Session

    func testSessionKeepsPaneIDsAndNames() throws {
        let id = UUID().uuidString.lowercased()
        let state = SessionState(tabs: [SessionTabState(
            panes: [SessionPaneState(type: "terminal", cwd: "/tmp", url: nil, id: id, name: "lead")],
            activePaneIndex: 0, customTitle: nil
        )], activeTabIndex: 0)
        let decoded = try JSONDecoder().decode(SessionState.self, from: JSONEncoder().encode(state))
        XCTAssertEqual(decoded.tabs[0].panes[0].id, id)
        XCTAssertEqual(decoded.tabs[0].panes[0].name, "lead")

        // Sessions saved before short ids have neither.
        let old = try JSONDecoder().decode(SessionState.self, from: Data("""
        {"activeTabIndex":0,"tabs":[{"activePaneIndex":0,"panes":[{"type":"terminal","cwd":"/tmp"}]}]}
        """.utf8))
        XCTAssertNil(old.tabs[0].panes[0].id)
        XCTAssertNil(old.tabs[0].panes[0].name)
    }

    // MARK: - Tab bar

    func testASinglePaneTabShowsItsNameBesideItsShortID() {
        let tab = TabModel()
        let pane = tab.panes[0]
        XCTAssertEqual(TabBarView.paneLabel(for: tab), "#\(pane.shortID)")
        pane.name = "build"
        XCTAssertEqual(TabBarView.paneLabel(for: tab), "#\(pane.shortID)  build")
        tab.addPane(PaneModel())
        XCTAssertNil(TabBarView.paneLabel(for: tab), "a split tab names its panes in their headers")
    }

    func testRenamingAPaneRedrawsTheTabBar() {
        let tab = TabModel()
        tab.title = "proj"
        let pane = tab.panes[0]
        let bar = TabBarView(frame: NSRect(x: 0, y: 0, width: 600, height: 30))
        bar.updateTabs([tab], activeIndex: 0)
        func titles() -> [String] {
            bar.subviews.compactMap { ($0 as? NSButton)?.attributedTitle.string }
        }
        XCTAssertFalse(titles().contains { $0.contains("deploy") })
        pane.name = "deploy"
        XCTAssertTrue(titles().contains { $0.contains("#\(pane.shortID)  deploy") }, "\(titles())")
    }

    // MARK: - Helpers

    private func decode(_ json: String) throws -> IPCCommand {
        try JSONDecoder().decode(IPCCommand.self, from: Data(json.utf8))
    }

    private func failure(_ result: Result<String, PaneNames.ResolveError>) -> String {
        if case .failure(let error) = result { return error.message }
        return "(resolved to \((try? result.get()) ?? ""))"
    }
}
