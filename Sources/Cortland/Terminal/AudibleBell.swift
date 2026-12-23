import AppKit

/// The beep for `[behavior] audible_bell`, at most one every 250 ms across all
/// panes, so a program that rings in a loop can't machine-gun it.
enum AudibleBell {
    static let interval: TimeInterval = 0.25
    static var beep: () -> Void = { NSSound.beep() }
    /// When it last beeped, in system uptime.
    static var lastBeep: TimeInterval?

    static func ring(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        if let lastBeep, now - lastBeep < interval { return }
        lastBeep = now
        beep()
    }
}
