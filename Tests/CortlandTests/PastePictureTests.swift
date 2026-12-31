import AppKit
import XCTest
@testable import Cortland

/// ⌘V with a picture on the clipboard.
@MainActor
final class PastePictureTests: XCTestCase {
    private var pasteboard: NSPasteboard!
    private var root: URL!
    private var panes: [TerminalViewController] = []

    override func setUp() async throws {
        pasteboard = NSPasteboard(name: NSPasteboard.Name("cortland-test-\(UUID().uuidString)"))
        root = FileManager.default.temporaryDirectory.appendingPathComponent("cortland-paste-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        panes.forEach { $0.terminateProcess() }
        panes = []
        pasteboard.releaseGlobally()
        try? FileManager.default.removeItem(at: root)
    }

    private func putPicture(text: String? = nil) throws {
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8,
                                                 samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                 colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        pasteboard.clearContents()
        pasteboard.setData(try XCTUnwrap(rep.representation(using: .png, properties: [:])), forType: .png)
        if let text { pasteboard.setString(text, forType: .string) }
    }

    private func waitUntil(_ what: String, _ condition: () -> Bool) {
        let deadline = Date() + 20
        while !condition(), Date() < deadline { RunLoop.main.run(until: Date() + 0.02) }
        XCTAssertTrue(condition(), what)
    }

    /// A pane that prints `marks` and records what reaches its input in `name`.
    private func pane(_ name: String, marks: String) -> TerminalViewController {
        let script = "stty raw -echo; printf '\(marks)'; touch \(name).ready; exec cat > \(name)"
        let pane = TerminalViewController(config: Config(), initialDirectory: root.path, command: ["/bin/sh", "-c", script])
        panes.append(pane)
        pane.view.setFrameSize(NSSize(width: 800, height: 500))
        pane.view.layoutSubtreeIfNeeded()
        waitUntil("\(name) runs") { FileManager.default.fileExists(atPath: root.appendingPathComponent("\(name).ready").path) }
        return pane
    }

    private func input(_ name: String) -> String {
        (try? String(contentsOf: root.appendingPathComponent(name), encoding: .utf8)) ?? ""
    }

    func test_pastedPictureReachesARunningProgram() throws {
        let prompt = "\\033]133;A\\007", command = "\\033]133;C;Y2F0\\007"
        try putPicture()

        let running = pane("running", marks: prompt + command)
        waitUntil("the command runs") { running.isCommandRunning }
        XCTAssertFalse(running.hasUnsentInput)
        XCTAssertTrue(running.pastePicture(from: pasteboard))
        waitUntil("Ctrl+V arrives") { !input("running").isEmpty }
        XCTAssertEqual(input("running"), "\u{16}")
        XCTAssertTrue(running.hasUnsentInput, "the person's own input")

        // At a prompt, and without shell integration.
        for (name, marks) in [("prompt", prompt), ("plain", "")] {
            let pane = pane(name, marks: marks)
            XCTAssertTrue(pane.pastePicture(from: pasteboard))
            waitUntil("the path arrives") { input(name).hasSuffix(".png'") }
            let path = input(name).trimmingCharacters(in: CharacterSet(charactersIn: "'"))
            XCTAssertEqual(input(name), "'\(path)'")
            XCTAssertTrue(FileManager.default.fileExists(atPath: path))
            try? FileManager.default.removeItem(atPath: path)
        }

        // Text beside the picture is left to the ordinary paste.
        try putPicture(text: "words")
        XCTAssertFalse(running.pastePicture(from: pasteboard))
        RunLoop.main.run(until: Date() + 0.3)
        XCTAssertEqual(input("running"), "\u{16}")
    }
}
