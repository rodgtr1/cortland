import Darwin
import SwiftTerm
import XCTest
@testable import Cortland

/// Closing a pane ends what runs in it: an interactive shell ignores SIGTERM.
@MainActor
final class PaneCloseProcessTests: XCTestCase {
    private func waitUntil(_ what: String, timeout: TimeInterval = 10, _ condition: () -> Bool) {
        let deadline = Date() + timeout
        while !condition(), Date() < deadline { RunLoop.main.run(until: Date() + 0.05) }
        XCTAssertTrue(condition(), what)
    }

    private func isGone(_ pid: pid_t) -> Bool {
        kill(pid, 0) != 0 && errno == ESRCH
    }

    /// The program in the foreground and one in the background, both children
    /// of an interactive shell, as an agent or a dev server is.
    private func assertClosingEnds(_ shell: [String], line: UInt = #line) throws {
        let pane = PaneModel()
        pane.createTerminalViewController(config: Config(), command: shell)
        let terminal = try XCTUnwrap(pane.terminalViewController)
        terminal.loadViewIfNeeded()
        let view = try XCTUnwrap(terminal.view.subviews.compactMap { $0 as? LocalProcessTerminalView }.first)
        waitUntil("the shell starts") { terminal.isProcessRunning }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func pid(_ name: String) -> pid_t? {
            (try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8))
                .flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        }
        let start = "sh -c 'echo $$ > \"$0\"; exec sleep 300'"
        terminal.send(text: "\(start) '\(dir.path)/back' &\n\(start) '\(dir.path)/fore'\n")
        waitUntil("both programs start") { pid("back") != nil && pid("fore") != nil }
        let pids = [view.process.shellPid, try XCTUnwrap(pid("back")), try XCTUnwrap(pid("fore"))]
        addTeardownBlock { for pid in pids where pid > 0 { kill(pid, SIGKILL) } }

        pane.shutdown()
        for (name, pid) in zip(["shell", "background", "foreground"], pids) {
            waitUntil("the \(name) program ends, and leaves no zombie") { self.isGone(pid) }
        }
    }

    func testClosingAPaneEndsItsZshAndWhatItRuns() throws {
        try assertClosingEnds(["/bin/zsh", "-f", "-i"])
    }

    func testClosingAPaneEndsItsBashAndWhatItRuns() throws {
        try assertClosingEnds(["/bin/bash", "--norc", "-i"])
    }
}
