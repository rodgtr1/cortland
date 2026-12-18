import AppKit
import SwiftTerm
import XCTest
@testable import Cortland

/// Preferences > About: build, install kind and renderer, and Copy
/// diagnostics, which copies exactly the report shown. A private pasteboard
/// keeps the real clipboard out of it.
@MainActor
final class DiagnosticsTests: XCTestCase {
    private var pasteboard: NSPasteboard!

    override func setUp() {
        pasteboard = NSPasteboard(name: NSPasteboard.Name("cortland-tests-\(UUID().uuidString)"))
    }

    override func tearDown() {
        pasteboard.releaseGlobally()
    }

    private func diagnostics(kind bundle: String = "/Applications/Cortland.app") -> Diagnostics {
        var o = Doctor.Options()
        o.bundleURL = URL(fileURLWithPath: bundle)
        o.version = "0.15.0"
        o.buildNumber = "42"
        o.caskrooms = []
        // A scratch home and no sockets: the person's own setup stays out of it.
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("diag-\(UUID().uuidString)")
        o.home = scratch
        o.environment = ["HOME": scratch.path]
        o.searchPath = []
        o.controlSocket = scratch.appendingPathComponent("c.sock").path
        o.daemonSocket = scratch.appendingPathComponent("d.sock").path
        return Diagnostics(options: o)
    }

    private let checks = [
        Doctor.Check(id: "app.version", label: "Cortland", status: .ok, detail: "version 0.15.0, build 42"),
        Doctor.Check(id: "git", label: "Git", status: .fail, detail: "not found on PATH", remedy: "Install git."),
        Doctor.Check(id: "agent.claude.hooks", label: "Claude Code hooks", status: .warn, detail: "not installed")
    ]

    func testBuildInstallAndRendererLines() {
        let d = diagnostics()
        XCTAssertEqual(d.versionLine, "Cortland 0.15.0, build 42")
        XCTAssertEqual(d.installLine, "Installed as: app bundle (Cortland.app)")
        XCTAssertEqual(d.rendererLine, "Renderer: not known yet")
        XCTAssertEqual(diagnostics(kind: "/x/.build/debug").installLine,
                       "Installed as: a build directory or a copy made by hand")
    }

    func testReportIsWhatIsCopied() throws {
        let d = diagnostics()
        XCTAssertFalse(d.copy(to: pasteboard), "nothing to copy before a run")
        d.finished(checks)
        XCTAssertEqual(d.report, Doctor.format(checks))
        XCTAssertEqual(d.failures, 1)
        XCTAssertEqual(d.warnings, 1)
        XCTAssertEqual(d.summary, "1 failed, 1 to look at")
        XCTAssertTrue(d.copy(to: pasteboard))
        XCTAssertEqual(pasteboard.string(forType: .string), d.report)
        XCTAssertEqual(d.copyFeedback(copied: true),
                       "Copied the report above (8 lines) to the clipboard. Nothing was sent anywhere.")
        XCTAssertTrue(d.copyFeedback(copied: false).hasPrefix("Couldn't copy"))
    }

    func testRefreshRunsTheReportOffTheMainThreadAndNamesTheRenderer() throws {
        let d = diagnostics()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView?.addSubview(TerminalView(frame: NSRect(x: 0, y: 0, width: 200, height: 100)))
        let done = expectation(description: "report")
        var changes = 0
        d.onChange = {
            changes += 1
            if !d.running { done.fulfill() }
        }
        d.refresh(window: window)
        XCTAssertTrue(d.running)
        d.refresh(window: window) // ignored while one runs
        wait(for: [done], timeout: 30)
        XCTAssertEqual(changes, 2)
        XCTAssertEqual(d.renderer, "coregraphics")
        XCTAssertEqual(d.rendererLine, "Renderer: coregraphics (in use by this window)")
        XCTAssertTrue(d.report.contains("coregraphics (in use by this window)"))
        XCTAssertTrue(d.report.hasPrefix("Cortland doctor (read-only; nothing was changed)"))
        XCTAssertFalse(d.report.contains(NSHomeDirectory()))
    }

    func testObservedRenderer() {
        XCTAssertNil(Diagnostics.observedRenderer(in: nil))
        let empty = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        XCTAssertNil(Diagnostics.observedRenderer(in: empty), "no terminal yet: not known")
        XCTAssertEqual(Diagnostics.rendererName(usesMetal: true), "metal")
        XCTAssertEqual(Diagnostics.rendererName(usesMetal: false), "coregraphics")
    }
}
