import Cocoa
import CortlandCore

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

// `Cortland --remote <host>`: a window on another machine. One that's open
// already comes forward instead, with a new tab.
var remoteLock: RemoteWindowLock?
if let target = RemoteWindow.target(in: CommandLine.arguments) {
    guard !target.isEmpty else {
        fputs("Usage: Cortland --remote <host>\n", stderr)
        exit(2)
    }
    let configPath = NSHomeDirectory() + "/.config/cortland/config.toml"
    let host = RemoteHost.resolve(target, configured: RemoteConfig.load(configPath)?.hosts ?? [])
    switch RemoteWindowLock.take(RemoteWindowLock.path(for: host)) {
    case .success(let lock)?:
        remoteLock = lock
    case .failure(let held)?:
        if held.pid > 0 {
            NSRunningApplication(processIdentifier: held.pid)?.activate()
            kill(held.pid, SIGUSR1)
        }
        exit(0)
    case nil:
        fputs("Cortland couldn't make its lock file in \(RemoteWindowLock.directory)\n", stderr)
        exit(1)
    }
    RemoteWindow.current = RemoteWindow(host: host)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate

// Another launch for this host asks for the window (RemoteWindowLock).
var raiseSignal: (any DispatchSourceSignal)?
if let remoteLock {
    signal(SIGUSR1, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
    source.setEventHandler { MainActor.assumeIsolated { delegate.mainWindowController?.raiseRemoteWindow() } }
    source.resume()
    raiseSignal = source
    remoteLock.publish()
}

// Run the application
app.run()
