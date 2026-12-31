import Cocoa
import CortlandCore
import XCTest
@testable import Cortland

/// Preferences > Agents > Sandbox: `[sandbox] enabled`, `auto_approve` and `allow_network`,
/// and what turning it on shows.
@MainActor
final class PreferencesSandboxTests: XCTestCase {
    private var path: String!

    override func setUp() async throws {
        path = NSTemporaryDirectory() + "sandbox-prefs-\(UUID().uuidString)/config.toml"
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent)
    }

    private func button(_ title: String, _ preferences: PreferencesWindowController) throws -> NSButton {
        let tabs = try XCTUnwrap(preferences.window?.contentViewController as? NSTabViewController)
        let view = try XCTUnwrap(tabs.tabViewItems.first { $0.label == "Agents" }?.viewController?.view)
        return try XCTUnwrap(SidebarPanelFixtures.all(view, NSButton.self).first { $0.title == title })
    }

    func testTheSwitchesWriteTheConfig() throws {
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try """
        [sandbox]
        auto_approve = false
        extra_rw = ["~/notes"]

        [[sandbox.profile]]
        path = "~/Repos/site"
        """.write(toFile: path, atomically: true, encoding: .utf8)
        let preferences = PreferencesWindowController(config: Config.load(from: path))
        defer { preferences.close() }
        preferences.configPath = path

        let enabled = try button("Sandbox new panes by default", preferences)
        let network = try button("Allow network in sandboxed panes", preferences)
        XCTAssertEqual(enabled.state, .off)
        XCTAssertEqual(network.state, .on)
        let autoApprove = try button("Auto-approve edits in sandboxed panes", preferences)
        XCTAssertEqual(autoApprove.state, .off)

        enabled.performClick(nil)
        network.performClick(nil)
        var saved = try XCTUnwrap(Config.load(from: path).sandbox)
        XCTAssertTrue(saved.enabled)
        XCTAssertFalse(saved.allowNetwork)
        XCTAssertFalse(saved.autoApprove, "the other keys stay")
        XCTAssertEqual(saved.extraReadWrite, ["~/notes"])
        XCTAssertEqual(saved.profiles?.map(\.path), ["~/Repos/site"])

        enabled.performClick(nil)
        network.performClick(nil)
        saved = try XCTUnwrap(Config.load(from: path).sandbox)
        XCTAssertFalse(saved.enabled)
        XCTAssertTrue(saved.allowNetwork)

        autoApprove.performClick(nil)
        XCTAssertEqual(Config.load(from: path).sandbox?.autoApprove, true)
        autoApprove.performClick(nil)
        saved = try XCTUnwrap(Config.load(from: path).sandbox)
        XCTAssertFalse(saved.autoApprove)
        XCTAssertTrue(saved.allowNetwork)
        XCTAssertEqual(saved.extraReadWrite, ["~/notes"])
    }

    func testApprovalsHelpNamesTheMenuItemAndFits() throws {
        let preferences = PreferencesWindowController(config: Config())
        defer { preferences.close() }
        let tabs = try XCTUnwrap(preferences.window?.contentViewController as? NSTabViewController)
        let index = try XCTUnwrap(tabs.tabViewItems.firstIndex { $0.label == "Approvals" })
        tabs.selectedTabViewItemIndex = index
        let view = try XCTUnwrap(tabs.tabViewItems[index].viewController?.view)
        view.layoutSubtreeIfNeeded()
        let help = try XCTUnwrap(SidebarPanelFixtures.all(view, NSTextField.self).first {
            $0.stringValue.hasSuffix("for this session only, choose View > Auto-approve Agent Edits.")
        })
        let shown = help.intrinsicContentSize.height
        help.maximumNumberOfLines = 0
        XCTAssertEqual(shown, help.intrinsicContentSize.height, "none of it is cut off")

        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.effectiveAppearance.performAsCurrentDrawingAppearance { view.cacheDisplay(in: view.bounds, to: rep) }
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cortland-preferences-approvals")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: folder.appendingPathComponent("approvals.png"))
    }

    func testAutoApproveIsOnWhenTheConfigDoesNotSay() throws {
        let preferences = PreferencesWindowController(config: Config.load(from: path))
        defer { preferences.close() }
        XCTAssertEqual(try button("Auto-approve edits in sandboxed panes", preferences).state, .on)
    }

    func testTheTabMenuOffersSandboxedPanesOnlyWhenTheSandboxIsOn() {
        final class Host: TabBarDelegate {
            var tabBarOffersSandbox = false
            var asked: [SandboxedOpen] = []
            func tabBar(_ tabBar: TabBarView, didSelectTab index: Int) {}
            func tabBar(_ tabBar: TabBarView, didCloseTab index: Int) {}
            func tabBar(_ tabBar: TabBarView, didMoveTab fromIndex: Int, to toIndex: Int) {}
            func tabBar(_ tabBar: TabBarView, didRenameTab index: Int, to title: String?) {}
            func tabBar(_ tabBar: TabBarView, didRequestFreshSessionForTab index: Int) {}
            func tabBar(_ tabBar: TabBarView, didRequestRenamePaneForTab index: Int) {}
            func tabBar(_ tabBar: TabBarView, didRequest open: SandboxedOpen, forTab index: Int) { asked.append(open) }
        }
        let host = Host()
        let bar = TabBarView(frame: NSRect(x: 0, y: 0, width: 600, height: 30))
        bar.delegate = host
        bar.updateTabs([TabModel()], activeIndex: 0)
        let titles = ["New Sandboxed Tab", "Split Sandboxed Pane", "Split Offline Sandboxed Pane"]
        XCTAssertTrue(bar.menu(forTab: 0).items.allSatisfy { !titles.contains($0.title) })

        host.tabBarOffersSandbox = true
        let menu = bar.menu(forTab: 0)
        for title in titles {
            let index = menu.indexOfItem(withTitle: title)
            XCTAssertGreaterThanOrEqual(index, 0, title)
            if index >= 0 { menu.performActionForItem(at: index) }
        }
        XCTAssertEqual(host.asked, [.tab, .split, .offlineSplit])

        let agentView = TabModel()
        agentView.isAgentView = true
        bar.updateTabs([agentView], activeIndex: 0)
        XCTAssertEqual(bar.menu(forTab: 0).items.map(\.title).filter(titles.contains), ["New Sandboxed Tab"])
    }

    func testAPaneHeaderSaysItIsSandboxed() {
        let header = PaneHeaderView()
        func badges(_ sandbox: PaneLaunch.SandboxState?) -> [String] {
            header.update(shortID: "1", name: nil, fullID: "x", sandbox: sandbox)
            return SidebarPanelFixtures.all(header, NSButton.self).filter { !$0.isHidden }.map(\.title)
        }
        var state = PaneLaunch.SandboxState(root: "/tmp/w", allowNetwork: true, gitConfigProtected: true)
        XCTAssertEqual(badges(state), ["Sandboxed · open network"])
        state.hosts = ["a.test"]
        XCTAssertEqual(badges(state), ["Sandboxed · listed hosts"])
        state.allowNetwork = false
        XCTAssertEqual(badges(state), ["Sandboxed · offline"])
        XCTAssertEqual(badges(nil), [])
    }

    func testClickingTheBadgeShowsWhereItCanWriteAndItsNetwork() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.orderFront(nil)
        func click(_ sandbox: PaneLaunch.SandboxState) throws -> String {
            let header = PaneHeaderView()
            header.frame = NSRect(x: 0, y: 200, width: 600, height: PaneHeaderView.height)
            window.contentView?.addSubview(header)
            defer { header.sandboxPopover?.close() }
            header.update(shortID: "1", name: nil, fullID: "x", sandbox: sandbox)
            header.layoutSubtreeIfNeeded()
            try XCTUnwrap(SidebarPanelFixtures.all(header, NSButton.self).first).performClick(nil)
            let view = try XCTUnwrap(header.sandboxPopover?.contentViewController?.view)
            let text = try XCTUnwrap(SidebarPanelFixtures.all(view, NSTextField.self).first)
            XCTAssertGreaterThanOrEqual(text.frame.width, 380)
            XCTAssertGreaterThanOrEqual(view.frame.height, text.intrinsicContentSize.height, "all of it shows")
            return text.stringValue
        }
        var state = PaneLaunch.SandboxState(root: "/tmp/w", allowNetwork: true, gitConfigProtected: true)
        let open = try click(state)
        XCTAssertTrue(open.contains("writes only in /tmp/w, temporary folders"), open)
        XCTAssertTrue(open.hasSuffix("\nNetwork: open. It can reach any host, and this machine's localhost."), open)

        state.hosts = ["a.test", "*.b.test"]
        let listed = try click(state)
        XCTAssertTrue(listed.hasSuffix("\nNetwork: listed hosts. It can reach only: a.test, *.b.test."), listed)
        state.hosts = []
        let none = try click(state)
        XCTAssertTrue(none.hasSuffix("\nNetwork: listed hosts. It can reach no host: allow_hosts is empty."), none)

        state = PaneLaunch.SandboxState(root: "", allowNetwork: false, gitConfigProtected: true)
        let offline = try click(state)
        XCTAssertTrue(offline.contains("writes only in temporary folders"), offline)
        XCTAssertTrue(offline.hasSuffix("\nNetwork: offline."), offline)
    }
}
