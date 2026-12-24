import XCTest

/// With `NSSupportsAutomaticTermination`, macOS's loginwindow sends SIGTERM to
/// every process in the app's coalition 3 seconds after it quits. cortlandd and
/// the programs in its sessions are in that coalition (`setsid` doesn't leave
/// it), so quitting with "Quit and Keep Sessions" would end them all.
final class AutomaticTerminationTests: XCTestCase {
    func testInfoPlistDoesNotOptIntoAutomaticTermination() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // CortlandTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // repo root
        let data = try Data(contentsOf: root.appendingPathComponent("Info.plist"))
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        XCTAssertNotEqual(plist["NSSupportsAutomaticTermination"] as? Bool, true)
    }
}
