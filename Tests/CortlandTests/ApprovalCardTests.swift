import XCTest
import AppKit
@testable import Cortland

/// The cards under Pending approvals in the Agents panel.
@MainActor
final class ApprovalCardTests: XCTestCase {
    private final class PanelTabs: AgentDashboardDelegate {
        let tabs: [TabModel]
        init(_ tabs: [TabModel]) { self.tabs = tabs }
        func agentDashboardTabs(_ dashboard: AgentDashboardViewController) -> [TabModel] { tabs }
        func agentDashboard(_ dashboard: AgentDashboardViewController, didSelectPane paneID: UUID) {}
        func agentDashboard(_ dashboard: AgentDashboardViewController, didRequestTurnChangesIn repositoryPath: String,
                            followingPane paneID: UUID, focusedFilePath: String?) {}
    }

    private func views<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        view.subviews.flatMap { ($0 as? T).map { [$0] } ?? views(type, in: $0) }
    }

    private func labels(_ card: NSView) -> [String] {
        views(NSTextField.self, in: card).filter { !$0.isHiddenOrHasHiddenAncestor }.map(\.stringValue)
    }

    private func button(_ card: NSView, _ title: String) -> NSButton? {
        views(NSButton.self, in: card).first { $0.title == title }
    }

    private func card(_ path: String, _ reason: ApprovalPolicy.AskReason?, onResolve: @escaping (ApprovalOutcome) -> Void = { _ in })
        -> ApprovalCardView {
        ApprovalCardView(
            approval: PendingApproval(id: UUID(), paneID: nil, path: path, old: "a", new: "b", requestedAt: Date(),
                                      isAlwaysAsk: reason == .alwaysAsk, reason: reason),
            paneLabel: "Parity", contextLines: { 3 }, onResolve: onResolve)
    }

    func testCardSaysWhereTheFileIsWhyItAsksAndWho() {
        let card = card(NSHomeDirectory() + "/Repos/site/src/pages/index.astro", .outsideProject("cortland-parity"))
        XCTAssertEqual(labels(card), ["index.astro", "~/Repos/site/src/pages", "Outside this pane's project, cortland-parity.",
                                      "Parity · waiting 0s"])
        XCTAssertEqual(views(NSButton.self, in: card).map(\.title), ["Show diff", "Reject", "Approve", "Approve and remember…"])
        // From a cortlandd that doesn't say why.
        XCTAssertEqual(labels(self.card("/etc/hosts", nil)), ["hosts", "/etc", "Parity · waiting 0s"])
    }

    func testAlwaysAskCardOffersNoRemembering() {
        let card = card("/repo/.env", .alwaysAsk)
        XCTAssertTrue(labels(card).contains("Matches an always_ask rule, so it is always reviewed."))
        XCTAssertNil(button(card, "Approve and remember…"))
        XCTAssertNotNil(button(card, "Approve"))
    }

    func testButtonsAndRememberMenuResolve() {
        var outcomes: [ApprovalOutcome] = []
        let card = card("/repo/a.swift", .askMode) { outcomes.append($0) }
        button(card, "Reject")?.performClick(nil)
        button(card, "Approve")?.performClick(nil)
        let menu = card.rememberMenu()
        XCTAssertEqual(menu.items.map(\.title), ["This file, while this pane is open", "This folder, while this pane is open",
                                                 "Every edit in this pane, while it's open"])
        for index in menu.items.indices { menu.performActionForItem(at: index) }
        XCTAssertEqual(outcomes.map(\.accepted), [false, true, true, true, true])
        XCTAssertEqual(outcomes.map(\.remember), [.none, .none, .file, .folder, .session])
    }

    /// Who is asking, in the panel itself. Saves the panel as a PNG in the
    /// temporary folder.
    func testPanelNamesThePane() throws {
        let single = TabModel(createInitialPane: false), split = TabModel(createInitialPane: false)
        let alone = PaneModel(), named = PaneModel(), unnamed = PaneModel()
        single.addPane(alone)
        [named, unnamed].forEach(split.addPane)
        single.customTitle = "Release notes"
        split.customTitle = "Parity"
        named.name = "reviewer"

        let queue = ApprovalQueue.shared
        XCTAssertTrue(queue.pending.isEmpty)
        let home = NSHomeDirectory()
        let ids = [
            queue.enqueue(paneID: unnamed.id, path: home + "/Repos/cortland-site.worktrees/cards/src/content/docs/docs/features/approvals.mdx",
                          old: "a", new: "b", reason: .outsideProject("cortland-parity")) { _ in },
            queue.enqueue(paneID: named.id, path: home + "/Repos/cortland-parity/.env", old: "a", new: "b",
                          isAlwaysAsk: true, reason: .alwaysAsk) { _ in },
            queue.enqueue(paneID: alone.id, path: home + "/notes.md", old: "a", new: "b", reason: .noProject) { _ in },
        ]
        defer { ids.forEach { queue.withdraw(id: $0) } }

        let tabs = PanelTabs([single, split])
        let vc = AgentDashboardViewController()
        vc.delegate = tabs
        let size = NSSize(width: 280, height: 620)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentViewController = vc
        window.setContentSize(size)
        defer { window.close() }
        vc.reload()
        vc.view.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date() + 0.1)
        vc.view.layoutSubtreeIfNeeded()

        let waiting = views(ApprovalCardView.self, in: vc.view).map { labels($0).first { $0.contains(" · waiting ") }?
            .components(separatedBy: " · waiting ").first }
        XCTAssertEqual(waiting, ["Parity · #\(unnamed.shortID)", "Parity · reviewer", "Release notes"])

        for card in views(ApprovalCardView.self, in: vc.view) {
            for label in views(NSTextField.self, in: card) {
                XCTAssertTrue(card.bounds.contains(label.convert(label.bounds, to: card)), "\(label.stringValue) fits its card")
            }
        }

        vc.view.wantsLayer = true
        vc.view.layer?.backgroundColor = AppTheme.sidebarBackground.cgColor
        let rep = try XCTUnwrap(vc.view.bitmapImageRepForCachingDisplay(in: vc.view.bounds))
        vc.view.effectiveAppearance.performAsCurrentDrawingAppearance { vc.view.cacheDisplay(in: vc.view.bounds, to: rep) }
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cortland-approval-cards")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: folder.appendingPathComponent("cards.png"))
    }
}
