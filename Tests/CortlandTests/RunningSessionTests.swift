import XCTest
@testable import Cortland

/// Session Recall goes to a session still running instead of resuming a second copy.
final class RunningSessionTests: XCTestCase {
    private let log = "/Users/me/.claude/projects/-repo/abc.jsonl"
    private let pane = UUID(), other = UUID(), worker = UUID()

    func testAPaneRunningItIsFound() {
        let found = RunningSession.find(log: log, sessionLogs: [pane: log, other: "/x/other.jsonl"],
                                        panes: [pane, other], headless: [])
        XCTAssertEqual(found, .pane(pane))
    }

    func testAHeadlessWorkerRunningItIsFound() {
        let found = RunningSession.find(log: log, sessionLogs: [worker: log], panes: [pane], headless: [worker])
        XCTAssertEqual(found, .headless(worker))
    }

    func testNothingRunningItResumesAsBefore() {
        XCTAssertNil(RunningSession.find(log: log, sessionLogs: [pane: "/x/other.jsonl"], panes: [pane], headless: []))
        XCTAssertNil(RunningSession.find(log: "", sessionLogs: [pane: ""], panes: [pane], headless: []))
    }

    /// A log left from a pane or worker that is gone doesn't count.
    func testALogOfAPaneThatIsGoneIsIgnored() {
        XCTAssertNil(RunningSession.find(log: log, sessionLogs: [pane: log], panes: [], headless: []))
    }

    /// Two places seem to run it: which one is unclear, so it resumes as before.
    func testTwoPlacesRunningItIsAmbiguous() {
        XCTAssertNil(RunningSession.find(log: log, sessionLogs: [pane: log, worker: log], panes: [pane], headless: [worker]))
    }

    func testTheSameLogBySymlinkMatches() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("real"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let real = dir.appendingPathComponent("real/s.jsonl")
        FileManager.default.createFile(atPath: real.path, contents: nil)
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("link"),
                                                   withDestinationURL: dir.appendingPathComponent("real"))
        let found = RunningSession.find(log: dir.appendingPathComponent("link/s.jsonl").path,
                                        sessionLogs: [pane: real.path], panes: [pane], headless: [])
        XCTAssertEqual(found, .pane(pane))
    }
}
