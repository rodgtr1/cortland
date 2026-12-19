import AppKit
import SwiftTerm

/// Preferences > About: the `cortland doctor` report (Doctor.swift) inside the
/// window, with the build's version and install kind, the renderer in use,
/// and a Copy diagnostics action. Linux's src/diagnostics.cpp.
///
/// `refresh` runs `Doctor.run` once off the main thread (each probe is
/// bounded, so a run ends within seconds) and ignores calls while one runs.
/// The renderer, which the command line can't see, is read from the window's
/// terminal views and mapped to a fixed name, so the report stays an allowlist.
///
/// `copy` puts `report` on the pasteboard: `cortland doctor`'s plain text,
/// the same checks the table on About shows.
/// Nothing is uploaded, installed or written anywhere else.
final class Diagnostics {
    private(set) var report = ""
    /// The last run's checks, for the table on About; `report` is their text.
    private(set) var checks: [Doctor.Check] = []
    private(set) var running = false
    private(set) var failures = 0
    private(set) var warnings = 0
    private(set) var renderer: String?
    let installKind: Doctor.InstallKind
    let version: String
    let buildNumber: String
    /// Called on the main thread when a run starts or finishes.
    var onChange: () -> Void = {}
    private let options: Doctor.Options

    init(options: Doctor.Options = Doctor.Options()) {
        self.options = options
        installKind = Doctor.installKind(bundleURL: options.bundleURL ?? Bundle.main.bundleURL,
                                         caskrooms: options.caskrooms)
        let short = options.version ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let build = options.buildNumber ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        version = Doctor.safeVersion(short)
        buildNumber = Doctor.safeBuildNumber(build)
    }

    /// "Cortland 0.14.0, build 42".
    var versionLine: String { "Cortland \(version), build \(buildNumber)" }

    var installLine: String {
        switch installKind {
        case .app: return "Installed as: app bundle (Cortland.app)"
        case .homebrew: return "Installed as: Homebrew cask (brew install --cask cortland)"
        case .build: return "Installed as: a build directory or a copy made by hand"
        }
    }

    var rendererLine: String {
        renderer.map { "Renderer: \($0) (in use by this window)" } ?? "Renderer: not known yet"
    }

    /// "1 failed, 2 to look at".
    var summary: String { "\(failures) failed, \(warnings) to look at" }

    /// The renderer the terminal views in `window` draw with, as a fixed name:
    /// "metal" (SwiftTerm's GPU renderer) or "coregraphics" (CoreText drawing
    /// into Core Animation layers). Nil when the window has no terminal yet.
    static func observedRenderer(in window: NSWindow?) -> String? {
        guard let root = window?.contentView else { return nil }
        var usesMetal: Bool?
        func walk(_ view: NSView) {
            if usesMetal == true { return }
            if let terminal = view as? TerminalView {
                usesMetal = (usesMetal ?? false) || terminal.isUsingMetalRenderer
            }
            view.subviews.forEach(walk)
        }
        walk(root)
        return usesMetal.map(Self.rendererName(usesMetal:))
    }

    static func rendererName(usesMetal: Bool) -> String { usesMetal ? "metal" : "coregraphics" }

    /// Runs the report again unless a run is in progress. `window` gives the
    /// renderer actually in use.
    func refresh(window: NSWindow?) {
        if let seen = Self.observedRenderer(in: window) { renderer = seen }
        guard !running else { return }
        running = true
        onChange()
        var options = self.options
        options.renderer = renderer
        let runOptions = options
        DispatchQueue.global(qos: .userInitiated).async {
            let checks = Doctor.run(runOptions)
            DispatchQueue.main.async { [weak self] in self?.finished(checks) }
        }
    }

    /// Fills in a finished run. Internal for tests.
    func finished(_ checks: [Doctor.Check]) {
        self.checks = checks
        report = Doctor.format(checks)
        failures = checks.filter { $0.status == .fail }.count
        warnings = checks.filter { $0.status == .warn }.count
        running = false
        onChange()
    }

    /// Copies `report`; false when there is nothing to copy yet or the
    /// pasteboard didn't take it.
    @discardableResult
    func copy(to pasteboard: NSPasteboard = .general) -> Bool {
        guard !report.isEmpty, !running else { return false }
        pasteboard.clearContents()
        guard pasteboard.setString(report, forType: .string) else { return false }
        return pasteboard.string(forType: .string) == report
    }

    /// What the button says after a copy.
    func copyFeedback(copied: Bool) -> String {
        copied
            ? "Copied the report above (\(report.split(separator: "\n", omittingEmptySubsequences: false).count - 1) "
                + "lines) to the clipboard. Nothing was sent anywhere."
            : "Couldn't copy: the clipboard didn't take it. Select the text above and copy it instead."
    }
}
