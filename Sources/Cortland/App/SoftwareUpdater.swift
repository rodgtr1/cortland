import Cocoa
import Sparkle

/// What `Info.plist` says about self-updating, read without touching Sparkle so
/// it can be checked against a plain dictionary in tests.
///
/// Both keys have to be there and well formed. A missing or malformed one is
/// not an error to shout about — an unbundled `swift run` build legitimately
/// has neither — it just means this build cannot update itself, and the menu
/// item says so by staying disabled.
nonisolated struct SoftwareUpdateSettings: Sendable, Equatable {
    let feedURL: String?
    let publicEDKey: String?

    init(infoDictionary: [String: Any]?) {
        feedURL = infoDictionary?["SUFeedURL"] as? String
        publicEDKey = infoDictionary?["SUPublicEDKey"] as? String
    }

    /// True when this build can check for updates: an https feed (Sparkle
    /// refuses plain http except on localhost) and a 32-byte Ed25519 public key.
    var isConfigured: Bool {
        unconfiguredReason == nil
    }

    /// Why updates are off, phrased for the log. `nil` when they are on.
    var unconfiguredReason: String? {
        guard let feedURL, !feedURL.isEmpty else {
            return "no SUFeedURL in Info.plist"
        }
        guard let url = URL(string: feedURL), let scheme = url.scheme?.lowercased() else {
            return "SUFeedURL is not a URL"
        }
        // Sparkle itself enforces this; catching it here keeps a typo from
        // becoming a runtime error dialog on someone's first launch.
        if scheme != "https" && !(scheme == "http" && (url.host == "localhost" || url.host == "127.0.0.1")) {
            return "SUFeedURL must be https (or http on localhost)"
        }
        guard let publicEDKey, !publicEDKey.isEmpty else {
            return "no SUPublicEDKey in Info.plist"
        }
        guard let decoded = Data(base64Encoded: publicEDKey), decoded.count == 32 else {
            return "SUPublicEDKey is not a base64 32-byte Ed25519 key"
        }
        return nil
    }
}

/// Whether quitting now installs an update: Sparkle's installer has one and
/// waits for this app to exit, then replaces the bundle.
nonisolated struct PendingInstall: Sendable, Equatable {
    private(set) var installsOnQuit = false

    /// Sparkle's installer has the update, to install on quit or on Install and Relaunch.
    mutating func installerHasUpdate() { installsOnQuit = true }

    /// The person chose Skip This Version, which cancels the installer.
    mutating func skipped() { installsOnQuit = false }

    /// An update cycle ended with this `SUError` code. Unpacking, checking and
    /// installing errors (3000 to 4999) end the installer. The others, such as
    /// "no update found" on a later check, leave a waiting one be.
    mutating func failed(code: Int) {
        if (3000..<5000).contains(code) { installsOnQuit = false }
    }
}

/// A build made from source keeps the release's short version, but its
/// `CFBundleVersion` is the commit, which Sparkle ranks below any release
/// number. This compares such a build as the release its short version names, so
/// only a release with a higher short version counts as newer.
nonisolated final class SourceBuildVersionComparator: NSObject, SUVersionComparison {
    private let hostVersion: String
    private let releaseNumber: String

    /// `nil` for a release, whose `CFBundleVersion` is already that number
    /// (major × 10000 + minor × 100 + patch, docs/release-baseline.md).
    init?(infoDictionary: [String: Any]?) {
        guard let hostVersion = infoDictionary?["CFBundleVersion"] as? String,
              let short = infoDictionary?["CFBundleShortVersionString"] as? String
        else { return nil }
        let parts = short.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        let releaseNumber = String(parts[0] * 10_000 + parts[1] * 100 + parts[2])
        // Not "is it all digits": a commit hash can be.
        guard hostVersion != releaseNumber else { return nil }
        self.hostVersion = hostVersion
        self.releaseNumber = releaseNumber
    }

    func compareVersion(_ versionA: String, toVersion versionB: String) -> ComparisonResult {
        SUStandardVersionComparator.default.compareVersion(
            versionA == hostVersion ? releaseNumber : versionA,
            toVersion: versionB == hostVersion ? releaseNumber : versionB)
    }
}

/// Owns the Sparkle updater for the app's lifetime.
///
/// Sparkle's defaults are kept as they come: it asks on first launch before
/// checking anything, checks on its own schedule after that, and always shows
/// the user the release notes and an Install button. Nothing installs silently.
final class SoftwareUpdater: NSObject {
    static let shared = SoftwareUpdater()

    private var controller: SPUStandardUpdaterController?

    private var pendingInstall = PendingInstall()

    /// Quitting now installs an update.
    var installsUpdateOnQuit: Bool { pendingInstall.installsOnQuit }

    /// Starts the updater if this build is configured for it. Safe to call once
    /// from `applicationDidFinishLaunching`; later calls are ignored.
    func start() {
        guard controller == nil else { return }

        let settings = SoftwareUpdateSettings(infoDictionary: Bundle.main.infoDictionary)
        if let reason = settings.unconfiguredReason {
            Log.info("Software updates off (\(reason))", category: "update")
            return
        }

        // startingUpdater: true kicks off Sparkle's own scheduling. UI and
        // consent are Sparkle's stock ones; the delegate only listens.
        controller = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: self,
            userDriverDelegate: nil
        )
        Log.info("Software updates on (feed \(settings.feedURL ?? "?"))", category: "update")
    }

    /// Whether "Check for Updates…" should be clickable. False in an unbundled
    /// or unconfigured build, and while a check is already running.
    var canCheckForUpdates: Bool {
        controller?.updater.canCheckForUpdates ?? false
    }

    /// The user asked for a check, so this one is never silent: Sparkle reports
    /// "you're up to date" as well as an available update.
    func checkForUpdates() {
        controller?.updater.checkForUpdates()
    }
}

extension SoftwareUpdater: SPUUpdaterDelegate {
    /// Sparkle deprecates custom comparators, but picking the item ourselves
    /// (`bestValidUpdate`) isn't enough: it still compares the pick this way.
    func versionComparator(for updater: SPUUpdater) -> (any SUVersionComparison)? {
        SourceBuildVersionComparator(infoDictionary: updater.hostBundle.infoDictionary)
    }

    func updater(_ updater: SPUUpdater, didExtractUpdate item: SUAppcastItem) {
        pendingInstall.installerHasUpdate()
    }

    /// Also covers an update whose installer an earlier run of the app started.
    func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        pendingInstall.installerHasUpdate()
    }

    func updater(_ updater: SPUUpdater, userDidMake choice: SPUUserUpdateChoice,
                 forUpdate updateItem: SUAppcastItem, state: SPUUserUpdateState) {
        if choice == .skip { pendingInstall.skipped() }
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: any Error) {
        pendingInstall.failed(code: (error as NSError).code)
    }
}
