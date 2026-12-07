import Foundation

/// Running inside `swift test`, where nothing may reach what the person is using.
enum TestProcess {
    static let isRunning = NSClassFromString("XCTestCase") != nil

    /// For panes' shells: no history file, and none of the person's startup files.
    static let shellEnvironment: [String] = {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cortland-test-zdotdir")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // After /etc/zshrc, which sets HISTFILE. Emptied, not unset, so that a bash
        // run from zsh doesn't choose its own. Without the file, zsh offers to write one.
        try? "HISTFILE=\n".write(to: directory.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
        return ["ZDOTDIR=\(directory.path)", "HISTFILE="]
    }()
}
