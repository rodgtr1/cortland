import CortlandDaemonProtocol
import CortlandIPCCore
import CortlandTelemetryCore
import XCTest
@testable import Cortland
@testable import CortlandCore

/// `open_url`: which links Cortland opens, and for whom. Nothing here reaches a browser.
@MainActor
final class WebLinkTests: XCTestCase {
    private final class Host: AutomationHost {
        var automationTabs: [TabModel] { [] }
        var activeAutomationTabID: UUID? { nil }
        var telemetryRates: [String: TelemetryRate] { [:] }
        func automationSplitController(forTab tabID: UUID) -> PaneSplitController? { nil }
        func automationCreateNewTab(workingDirectory: String?) {}
        func automationOpenFile(_ url: URL) {}
        func automationSetActiveTabAgentState(_ state: AgentState) {}
        var shouldAutoApproveEdits: Bool { false }
        var approvalConfig: ApprovalConfig { ApprovalConfig() }
        var automationWindow: NSWindow? { nil }
        func workingDirectory(forPane paneID: UUID?) -> String? { nil }
    }

    private final class Box: @unchecked Sendable { var response: IPCResponse? }

    private var host: Host?
    private var coordinator: AutomationCoordinator!
    private var opened: [String] = []
    private var browserError: String?

    override func setUp() async throws {
        let host = Host()
        self.host = host
        coordinator = AutomationCoordinator(host: host)
        opened = []
        browserError = nil
        coordinator.openInBrowser = { [unowned self] url, done in
            opened.append(url.absoluteString)
            done(browserError)
        }
    }

    private func state(network: Bool = true, hosts: [String]? = nil) -> PaneLaunch.SandboxState {
        PaneLaunch.SandboxState(root: "/work", allowNetwork: network, hosts: hosts, gitConfigProtected: true)
    }

    /// The error `open_url` answers with, nil when it opened.
    private func open(_ link: String, from sandbox: PaneLaunch.SandboxState? = nil) throws -> String? {
        let json = try JSONEncoder().encode(["action": "open_url", "url": link])
        guard case .command(let command) = IPCCommandType.parse(try JSONDecoder().decode(IPCCommand.self, from: json)) else {
            return "not parsed"
        }
        let box = Box()
        let answered = expectation(description: "answered")
        coordinator.ipcServer(IPCServer.shared, didReceiveCommand: command, fromProcess: 0,
                              sandboxedCaller: sandbox.map { SandboxedCaller(paneID: UUID(), sandbox: $0) },
                              onClientDisconnect: { _ in }) {
            box.response = $0
            answered.fulfill()
        }
        wait(for: [answered], timeout: 10)
        let response = try XCTUnwrap(box.response)
        return response.ok ? nil : response.error ?? "?"
    }

    func testWebLinksOpen() throws {
        let links = ["http://example.com", "https://example.com/a?b=c&d=%20#e", "HTTPS://Example.com:8443/", "http://127.0.0.1:3000/",
                     "http://[::1]:3000/", "https://example.com/@user?to=a@b.test&x=https://y.test"]
        for link in links {
            XCTAssertNil(try open(link), link)
            XCTAssertNil(try open(link, from: state()), link)
        }
        XCTAssertEqual(opened, links.flatMap { [$0, $0] })
    }

    func testEverythingElseIsRefused() throws {
        let long = "https://example.com/" + String(repeating: "a", count: WebLink.maximumBytes - 20)
        XCTAssertEqual(long.utf8.count, 8192)
        XCTAssertNil(try open(long))
        opened = []
        for link in [
            "", "example.com", "/etc/hosts", "~/file", "file:///etc/hosts", "file://localhost/etc/hosts", "FILE:///etc/hosts",
            "mailto:a@example.com", "x-apple.systempreferences:com.apple.preference", "ssh://example.com", "javascript:alert(1)",
            "http:", "https://", "https:///etc/hosts", "https:/example.com", "https:example.com", "https://?q", "https://:443/",
            "https://user@example.com", "https://user:pw@example.com", "https://:pw@example.com", "https://@example.com",
            "https://example.com\\@evil.test/", "https://example.com\\.evil.test/",
            "https://example.com/\n", "https://exa\tmple.com/", "https://example.com/\u{7f}", "https://example.com/\u{0}", "https://example.com/\u{85}",
            " https://example.com", "-a https://example.com", "https://example.com:99999/", long + "a",
        ] {
            XCTAssertEqual(try open(link), WebLink.refusal, link)
            XCTAssertEqual(try open(link, from: state()), WebLink.refusal, link)
        }
        XCTAssertEqual(opened, [])
        XCTAssertNil(IPCCommandType.from(try JSONDecoder().decode(IPCCommand.self, from: Data(#"{"action":"open_url"}"#.utf8))))
    }

    func testAnOfflinePaneOpensNothing() throws {
        for offline in [state(network: false), state(network: false, hosts: ["example.com"])] {
            XCTAssertEqual(try open("https://example.com", from: offline), "Not allowed from an offline pane: open_url")
        }
        XCTAssertEqual(opened, [])
    }

    func testAPaneLimitedToHostsOpensOnlyThose() throws {
        let limited = state(hosts: ["example.com", "*.a.test:8443", "plain.test:80"])
        let allowed = ["https://example.com/x", "https://EXAMPLE.com:443/", "https://b.a.test:8443/", "http://plain.test/",
                       "http://example.com:443/"]
        for link in allowed { XCTAssertNil(try open(link, from: limited), link) }
        XCTAssertEqual(opened, allowed)
        opened = []
        for (link, named) in [
            ("https://other.test/", "other.test:443"), ("https://example.com.evil.test/", "example.com.evil.test:443"),
            ("http://example.com/", "example.com:80"), ("https://example.com:8443/", "example.com:8443"),
            ("https://b.a.test/", "b.a.test:443"), ("https://plain.test/", "plain.test:443"), ("http://127.0.0.1/", "127.0.0.1:80"),
            ("https://other.test/?https://example.com", "other.test:443"), ("https://other.test#@example.com", "other.test:443"),
        ] {
            let refusal = try XCTUnwrap(open(link, from: limited), link)
            XCTAssertTrue(refusal.contains("allow_hosts, and \(named) isn't one"), refusal)
        }
        XCTAssertNotNil(try open("https://example.com", from: state(hosts: [])), "none listed")
        XCTAssertEqual(opened, [])
    }

    func testAnUnknownSandboxedCallerIsRefused() {
        for pane in [nil, UUID().uuidString] {
            let message = ForwardRequestMessage(reqId: 1, restricted: true, peerPid: 1, callerPane: pane,
                                                request: ["action": .string("open_url"), "url": .string("https://example.com")])
            guard case .failure(let refusal) = coordinator.sandboxedCaller(forwarded: message) else { return XCTFail("it was let in") }
            XCTAssertEqual(refusal.message, "Not allowed from a sandboxed pane Cortland can't find: open_url")
        }
    }

    func testFailures() throws {
        browserError = "it's gone"
        XCTAssertEqual(try open("https://example.com"), "Couldn't open the link: it's gone")
        opened = []
        host = nil
        XCTAssertEqual(try open("https://example.com"), "Couldn't open the link: Cortland has no window open.")
        XCTAssertEqual(opened, [])
    }
}
