import AppKit
import CortlandDaemonProtocol
import CortlandIPCCore
import CortlandTelemetryCore
import XCTest
@testable import Cortland
@testable import CortlandCore

/// The hosts a sandbox refused: what's kept, what would allow each, and whether
/// one stopped a worker's turn (Linux's refusedHosts*, networkTurn* tests).
final class RefusedHostsTests: XCTestCase {
    func testKeepsNamesPortsAndCountsOnly() {
        var refused = RefusedHosts()
        XCTAssertTrue(refused.add("Evil.Test", port: 443))
        XCTAssertTrue(refused.add("api.test", port: 8443))
        XCTAssertTrue(refused.add("evil.test", port: 443))
        XCTAssertTrue(refused.add("[2606:4700:0:0::1111]", port: 443))
        XCTAssertTrue(refused.add("::1", port: 8080))
        XCTAssertTrue(refused.add("10.0.0.1", port: 80))
        for other in ["http://user:secret@host/path", "a:b", "", "fe80::1%en0", "127.1", "with space.test", "[evil.test]"] {
            XCTAssertFalse(refused.add(other, port: 443), other)
        }
        XCTAssertEqual(refused.hosts.map(\.entry),
                       ["10.0.0.1:80", "[::1]:8080", "2606:4700::1111", "evil.test", "api.test:8443"], "the latest first")
        XCTAssertEqual(refused.hosts.map(\.count), [1, 1, 1, 2, 1])
        XCTAssertEqual(RefusedHosts(json: refused.json), refused)
        for host in refused.hosts {
            let one = RefusedHosts(entry: host.entry).hosts
            XCTAssertEqual(one.map(\.name), [host.name])
            XCTAssertEqual(one.map(\.port), [host.port])
        }
        XCTAssertTrue(RefusedHosts(entry: "cat: /x: denied").isEmpty)
    }

    func testKeepsTheLatest50() {
        var refused = RefusedHosts()
        refused.add("h0.test", port: 443)
        refused.add("h0.test", port: 443)
        for i in 1...51 { refused.add("h\(i).test", port: 443) }
        XCTAssertEqual(refused.hosts.count, 50)
        XCTAssertEqual(refused.hosts.first?.name, "h51.test")
        XCTAssertEqual(refused.dropped, 3, "h0's two, and h1's")
        XCTAssertEqual(RefusedHosts(json: refused.json), refused)
        let odd = RefusedHosts(json: ["hosts": .array([
            .object(["host": .string("http://x"), "port": .number(443)]), .object(["host": .string("a.test"), "port": .number(0)]),
            .object(["host": .string("b.test"), "port": .number(443), "count": .number(-4)]),
        ]), "dropped": .number(-1)])
        XCTAssertEqual(odd.hosts.map(\.name), ["b.test"])
        XCTAssertEqual(odd.hosts.first?.count, 1)
        XCTAssertEqual(odd.dropped, 0)
    }

    func testSaysWhatWouldAllowEach() {
        func remedy(_ config: SandboxConfig, _ host: String, paneHosts: [String] = ["a.test"]) -> RefusedHost.Remedy? {
            config.describe(RefusedHosts(entry: host), paneHosts: paneHosts, workspace: "/w/site", home: "/Users/nobody").hosts.first?.remedy
        }
        var config = SandboxConfig()
        config.allowHosts = ["a.test"]
        XCTAssertEqual(remedy(config, "b.test"), .line(#"allow_hosts = ["a.test", "b.test"]"#, table: "[sandbox]"))
        XCTAssertEqual(remedy(config, "b.test:8443"), .line(#"allow_hosts = ["a.test", "b.test:8443"]"#, table: "[sandbox]"))
        XCTAssertEqual(remedy(config, "10.0.0.1"), .note("An address can't be allowed, only a host name."))
        XCTAssertEqual(remedy(config, "a.test"), .note("It's on the list, but has no public address, so it can't be reached."))
        let now = RefusedHost.Remedy.note("config.toml allows it now: panes started from here on can reach it.")
        XCTAssertEqual(remedy(config, "a.test", paneHosts: []), now)
        // The repository's own list, when it has one.
        config.profiles = [.init(path: "/w/other", allowHosts: ["o.test"]), .init(path: "/w/site", allowHosts: [#"odd"\"#])]
        XCTAssertEqual(remedy(config, "b.test"), .line(#"allow_hosts = ["odd\"\\", "b.test"]"#,
                                                       table: #"[[sandbox.profile]] with path = "/w/site""#))
        XCTAssertEqual(remedy(SandboxConfig(), "b.test"), now, "no limit any more")

        let described = config.describe(RefusedHosts(entry: "b.test"), paneHosts: [], workspace: "", home: "/")
        XCTAssertEqual(described.json["refused_hosts"], .array([.object([
            "host": .string("b.test"), "port": .number(443), "count": .number(1),
            "config_line": .string(#"allow_hosts = ["a.test", "b.test"]"#), "config_table": .string("[sandbox]"),
        ])]))
        XCTAssertNil(described.json["refused_dropped"])
        XCTAssertEqual(Refusals(json: described.json), described)
        XCTAssertEqual(SandboxConfig().describe(RefusedHosts(), paneHosts: [], workspace: "", home: "/").json, [:])
    }

    // MARK: - The proxy

    func testTheProxyTellsWhatItRefusedAndReceived() throws {
        let rig = EgressRig()
        try rig.start(["example.com", "private.example.com", "down.example.com"])
        rig.serve("example.com")
        rig.serve("private.example.com", at: "10.0.0.5")
        rig.names["down.example.com"] = [EgressAddress("93.184.215.99")!]
        var refused: [String] = [], received = 0
        rig.proxy.onRefused = { refused.append("\($0) \($1)") }
        rig.proxy.onReceived = { received += 1 }
        for target in ["evil.test:443", "example.com:80", "10.0.0.1:443", "[::1]:8443", "private.example.com:443"] {
            XCTAssertEqual(rig.ending(try rig.connect(target)), 403, target)
        }
        let all = ["evil.test 443", "example.com 80", "10.0.0.1 443", "[::1] 8443", "private.example.com 443"]
        XCTAssertEqual(refused, all)
        // Not a refusal: a host that's down, a bad request, and another pane's program.
        XCTAssertEqual(rig.ending(try rig.connect("down.example.com:443")), 502)
        XCTAssertEqual(rig.ending(try rig.client("GET / HTTP/1.1\r\n\r\n")), 405)
        rig.isGranted = { _ in false }
        XCTAssertEqual(rig.ending(try rig.connect("other.test:443")), 403)
        rig.isGranted = { _ in true }
        XCTAssertEqual(refused, all)
        XCTAssertEqual(received, 0)

        let client = try rig.connect("example.com:443")
        XCTAssertEqual(rig.status(client), 200)
        XCTAssertEqual(received, 0, "its own answer isn't the host's")
        client.send(Array("hello".utf8))
        rig.wait(10, [client]) { client.text.hasSuffix("hello") }
        XCTAssertGreaterThan(received, 0)
    }

    // MARK: - A worker's turn

    func testWhatStoppedATurn() {
        var turn = NetworkTurn()
        XCTAssertEqual(turn.stoppedBy(screen: "fetch failed"), "")
        // Nothing listed answered: the host asked for most, whatever the screen says.
        turn.refused("metrics.test")
        for _ in 0..<3 { turn.refused("api.test") }
        turn.refused("version.test")
        XCTAssertEqual(turn.stoppedBy(screen: "all quiet"), "api.test")
        // It reached its model: only what the screen names, or a network error.
        turn.received()
        XCTAssertEqual(turn.stoppedBy(screen: "all quiet"), "")
        XCTAssertEqual(turn.stoppedBy(screen: "npm error fetch failed"), "api.test")
        XCTAssertEqual(turn.stoppedBy(screen: "Can't fetch https://Version.test/x"), "version.test")
        XCTAssertEqual(turn.stoppedBy(screen: "see https://versi\n  on.test/x"), "version.test", "a wrapped name")
        // One report may be the end of that very call; two is the agent going on.
        turn.agentBusy()
        XCTAssertEqual(turn.stoppedBy(screen: "fetch failed"), "api.test")
        turn.agentBusy()
        XCTAssertEqual(turn.stoppedBy(screen: "fetch failed"), "")
        // One it got past, still on the screen, says nothing of a later one.
        turn.refused("late.test:8443")
        XCTAssertEqual(turn.stoppedBy(screen: "api.test: fetch failed"), "")
        XCTAssertEqual(turn.stoppedBy(screen: "late.test: fetch failed"), "late.test:8443")
        turn.restart()
        XCTAssertEqual(turn.stoppedBy(screen: "late.test: fetch failed"), "")
        // After a takeover it isn't known what the turn saw.
        turn.restart(received: true)
        turn.refused("b.test")
        XCTAssertEqual(turn.stoppedBy(screen: ""), "")
        XCTAssertEqual(turn.stoppedBy(screen: "ECONNREFUSED"), "b.test")
    }

    func testANetworkErrorOnTheScreen() {
        for line in ["API Error: Unable to connect to API (ConnectionRefused)", "curl: (56) CONNECT tunnel failed, response 403",
                     "npm error network request failed, reason: connect ECONNREFUSED", "error sending request for url (https://x)",
                     "fatal: unable to access 'https://x/': Could not resolve host: x", "stream disconnected before completion",
                     "HTTP 403 Forbidden"] {
            XCTAssertEqual(Queue.networkErrorLine("one\n\(line)\n\n> \n"), line)
        }
        for line in ["API Error: 529 overloaded", "All 403x tests passed", "Done."] {
            XCTAssertEqual(Queue.networkErrorLine(line), "", line)
        }
    }

    func testTheHostABlockedItemNames() {
        var it = QueueItem(id: "qaaaa")
        it.state = .blocked
        for host in ["example.com", "example.com:8443", "2606:4700::1111", "[::1]:8443", "10.0.0.1"] {
            it.reason = "sandbox denied: \(host)"
            XCTAssertEqual(Queue.deniedHost(it), host)
            XCTAssertEqual(Queue.blockedKind(it), "sandbox")
        }
        for reason in ["sandbox denied: cat: /x: Operation not permitted", "sandbox denied: touch", "sandbox denied: /a/b.txt",
                       "sandbox denied: example.com, why?", "usage limit: example.com", "example.com"] {
            it.reason = reason
            XCTAssertEqual(Queue.deniedHost(it), "", reason)
        }
        it.reason = "sandbox denied: example.com"
        it.state = .running
        XCTAssertEqual(Queue.deniedHost(it), "")
    }

    // MARK: - In the window

    @MainActor
    private func refusals() -> Refusals {
        Refusals(hosts: [
            RefusedHost(name: "registry.npmjs.org", port: 443, count: 3,
                        remedy: .line(#"allow_hosts = ["api.anthropic.com", "registry.npmjs.org"]"#, table: "[sandbox]")),
            RefusedHost(name: "10.0.0.1", port: 8080, count: 1, remedy: .note("An address can't be allowed, only a host name.")),
        ], dropped: 4)
    }

    @MainActor
    func testThePaneLabelCountsThemAndItsPopupListsThem() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.orderFront(nil)
        let state = PaneLaunch.SandboxState(root: "/tmp/w", allowNetwork: true, hosts: ["api.anthropic.com"], gitConfigProtected: true)
        let header = PaneHeaderView()
        header.frame = NSRect(x: 0, y: 200, width: 600, height: PaneHeaderView.height)
        window.contentView?.addSubview(header)
        header.update(shortID: "1", name: nil, fullID: "x", sandbox: state, refusals: refusals())
        header.layoutSubtreeIfNeeded()
        let badge = try XCTUnwrap(SidebarPanelFixtures.all(header, NSButton.self).first)
        XCTAssertEqual(badge.title, "Sandboxed \u{B7} listed hosts \u{B7} 2 refused")
        XCTAssertEqual(badge.toolTip?.hasSuffix("\nClick to see the hosts it was refused."), true)
        badge.performClick(nil)
        defer { header.sandboxPopover?.close() }
        let view = try XCTUnwrap(header.sandboxPopover?.contentViewController?.view)
        let shown = SidebarPanelFixtures.all(view, NSTextField.self).filter { !($0.superview is NSButton) }.map(\.stringValue)
        XCTAssertEqual(Array(shown.dropFirst()), [
            "Hosts it was refused",
            "registry.npmjs.org:443 \u{B7} refused 3 times", "To allow it, under [sandbox]:",
            #"allow_hosts = ["api.anthropic.com", "registry.npmjs.org"]"#,
            "10.0.0.1:8080 \u{B7} refused once", "An address can't be allowed, only a host name.",
            "Refusals of other hosts, before these: 4", RefusedHostsView.footer,
        ])
        XCTAssertFalse(shown[0].contains("Click"))

        let copied = NSPasteboard(name: .init("cortland-test-\(UUID().uuidString)"))
        let before = RefusedHostsView.clipboard
        RefusedHostsView.clipboard = copied
        defer {
            RefusedHostsView.clipboard = before
            copied.releaseGlobally()
        }
        let copy = SidebarPanelFixtures.all(view, NSButton.self).filter { $0.title == "Copy" }
        XCTAssertEqual(copy.count, 1, "nothing to copy for an address")
        copy.first?.performClick(nil)
        XCTAssertEqual(copied.string(forType: .string), #"allow_hosts = ["api.anthropic.com", "registry.npmjs.org"]"#)
        XCTAssertEqual(copy.first?.title, "Copied")
    }

    @MainActor
    func testManyHostsScrollInThePopup() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.orderFront(nil)
        let header = PaneHeaderView()
        window.contentView?.addSubview(header)
        let many = (0..<50).map { RefusedHost(name: "h\($0).test", port: 443, count: 1, remedy: .line("allow_hosts = []", table: "[sandbox]")) }
        header.update(shortID: "1", name: nil, fullID: "x",
                      sandbox: PaneLaunch.SandboxState(root: "/w", allowNetwork: true, hosts: [], gitConfigProtected: true),
                      refusals: Refusals(hosts: many))
        try XCTUnwrap(SidebarPanelFixtures.all(header, NSButton.self).first).performClick(nil)
        defer { header.sandboxPopover?.close() }
        let scroll = try XCTUnwrap(header.sandboxPopover?.contentViewController?.view as? NSScrollView)
        XCTAssertLessThanOrEqual(scroll.frame.height, 500)
        XCTAssertGreaterThan(try XCTUnwrap(scroll.documentView).frame.height, 1500)
    }

    @MainActor
    private final class Host: AutomationHost {
        var automationTabs: [TabModel] { [] }
        var activeAutomationTabID: UUID? { nil }
        var telemetryRates: [String: TelemetryRate] { [:] }
        func automationSplitController(forTab tabID: UUID) -> PaneSplitController? { nil }
        func automationCreateNewTab(workingDirectory: String?) -> Bool { false }
        func automationOpenFile(_ url: URL) {}
        func automationSetActiveTabAgentState(_ state: AgentState) {}
        var shouldAutoApproveEdits: Bool { false }
        var approvalConfig: ApprovalConfig { ApprovalConfig() }
        var automationWindow: NSWindow? { nil }
        func workingDirectory(forPane paneID: UUID?) -> String? { nil }
    }

    /// From cortlandd's event, to a pane's label and its Agents row.
    @MainActor
    func testTheWindowFollowsWhatCortlanddSays() {
        let host = Host()
        let coordinator = AutomationCoordinator(host: host)
        let pane = UUID(), id = JSONValue.string(pane.uuidString.lowercased())
        var told: [UUID] = []
        let observer = NotificationCenter.default.addObserver(forName: .paneSandboxChanged, object: nil, queue: nil) { note in
            if let id = note.object as? UUID { told.append(id) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let event = refusals().json.merging(["kind": .string("refused_hosts"), "sessionId": .string("s"), "paneId": id]) { $1 }
        coordinator.handleDaemonStateEvent(event)
        coordinator.handleDaemonStateEvent(event)
        XCTAssertEqual(TerminalViewController.refusals[pane], refusals())
        XCTAssertEqual(told, [pane], "only a change is told")

        var worker = HeadlessWorker(paneID: pane, sessionID: "s", cwd: "/tmp/proj")
        func row() -> AgentDashboardViewController.Row {
            AgentDashboardViewController.rows(tabs: [], held: [], files: TurnChangedFilesStore(),
                                              headless: [.init(worker: worker)], refusals: TerminalViewController.refusals)[0]
        }
        XCTAssertNil(row().sandbox)
        let plain = AgentDashboardViewController.rowHeight(row())
        worker.sandbox = PaneLaunch.SandboxState(root: "/tmp/proj", allowNetwork: true, hosts: ["a.test"], gitConfigProtected: true)
        XCTAssertEqual(row().sandbox, "Sandboxed \u{B7} listed hosts \u{B7} 2 refused")
        XCTAssertTrue(row().wasRefused)
        XCTAssertGreaterThan(AgentDashboardViewController.rowHeight(row()), plain, "one more line")

        coordinator.handleDaemonStateEvent(["kind": .string("session_closed"), "sessionId": .string("s"), "paneId": id])
        XCTAssertNil(TerminalViewController.refusals[pane])
        XCTAssertEqual(row().sandbox, "Sandboxed \u{B7} listed hosts")
        XCTAssertFalse(row().wasRefused)
    }
}
