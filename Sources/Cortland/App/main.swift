import Cocoa

// `cortland --version` answers before anything starts a window.
if let version = VersionOption.answer(CommandLine.arguments) {
    print(version)
    exit(0)
}

// `cortland doctor` too: a read-only report that needs no window or display
// (Doctor.swift, docs/diagnostics.md in the Linux repository).
if Doctor.isCommand(CommandLine.arguments) {
    exit(Doctor.runCommand())
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate

// Run the application
app.run()
