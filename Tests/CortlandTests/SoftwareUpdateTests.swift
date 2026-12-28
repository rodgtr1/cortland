import Network
import Sparkle
import XCTest
@testable import Cortland

/// The self-update contract: what `Info.plist` promises Sparkle, and what
/// `scripts/make-appcast.sh` has to emit for a shipped build to accept an
/// update.
///
/// These are the parts that fail silently. A missing `SUPublicEDKey` disables
/// updates with nothing but a log line; a `CFBundleVersion` that doesn't move
/// leaves every existing install stranded on the old build with no error
/// anywhere. Both are cheap to assert and expensive to notice in the wild.
final class SoftwareUpdateTests: XCTestCase {

    /// The repo's checked-in `Info.plist` — the one `build-app.sh` copies into
    /// the bundle verbatim, so asserting on it is asserting on the build.
    private var repoInfoPlist: [String: Any] {
        get throws {
            let root = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()   // CortlandTests
                .deletingLastPathComponent()   // Tests
                .deletingLastPathComponent()   // repo root
            let data = try Data(contentsOf: root.appendingPathComponent("Info.plist"))
            let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
            return try XCTUnwrap(plist as? [String: Any])
        }
    }

    // MARK: - Info.plist

    func testShippedInfoPlistConfiguresSparkle() throws {
        let settings = SoftwareUpdateSettings(infoDictionary: try repoInfoPlist)
        XCTAssertNil(settings.unconfiguredReason)
        XCTAssertEqual(
            settings.feedURL,
            "https://github.com/rodgtr1/cortland/releases/latest/download/appcast.xml"
        )
    }

    /// The public key is half of a keypair whose private half exists only in a
    /// Keychain. Changing it strands every install that shipped with the old
    /// one, so it is pinned here rather than merely shape-checked.
    func testPublicKeyIsPinned() throws {
        let settings = SoftwareUpdateSettings(infoDictionary: try repoInfoPlist)
        XCTAssertEqual(settings.publicEDKey, "W5Jn7EJ/28kZ5Ml4wblCLvlr9N3Ih5pX2fs5SznPA98=")
    }

    // MARK: - Version monotonicity

    /// The build number a `major.minor.patch` version has to carry:
    /// major × 10000 + minor × 100 + patch (docs/release-baseline.md). The
    /// major term is what keeps 1.0.0 (`10000`) above 0.7.0 (`700`); without it
    /// 1.0.0 computes to `0` and Sparkle offers 0.7.0 as an "update".
    private func buildNumber(for version: String) throws -> Int {
        let parts = version.split(separator: ".").map { Int($0) ?? -1 }
        XCTAssertEqual(parts.count, 3, "version \(version) is not major.minor.patch")
        XCTAssertTrue(parts.allSatisfy { $0 >= 0 }, "version \(version) has a non-numeric component")
        XCTAssertLessThan(parts[1], 100, "the formula reserves 100 minor slots per major")
        XCTAssertLessThan(parts[2], 100, "the formula reserves 100 patch slots per minor")
        return parts[0] * 10_000 + parts[1] * 100 + parts[2]
    }

    /// `CFBundleVersion` is what Sparkle compares; `CFBundleShortVersionString`
    /// is what people read. They are bumped by hand, in two places, which is
    /// exactly the kind of edit that gets half-done.
    func testBundleVersionMatchesShortVersionFormula() throws {
        let plist = try repoInfoPlist
        let short = try XCTUnwrap(plist["CFBundleShortVersionString"] as? String)
        let build = try XCTUnwrap(plist["CFBundleVersion"] as? String)

        XCTAssertEqual(
            Int(build),
            try buildNumber(for: short),
            "CFBundleVersion \(build) does not match \(short) under major×10000+minor×100+patch"
        )
    }

    /// The numbers the formula has to produce, including the two that were
    /// already published under the old minor×100+patch rule — extending the
    /// formula must not renumber a shipped build.
    func testFormulaProducesTheDocumentedBuildNumbers() throws {
        XCTAssertEqual(try buildNumber(for: "0.5.0"), 500)
        XCTAssertEqual(try buildNumber(for: "0.7.0"), 700)
        XCTAssertEqual(try buildNumber(for: "0.7.1"), 701)
        XCTAssertEqual(try buildNumber(for: "1.0.0"), 10_000)
        XCTAssertEqual(try buildNumber(for: "1.0.1"), 10_001)
        XCTAssertEqual(try buildNumber(for: "2.3.4"), 20_304)
    }

    /// The whole point of the build number: it only ever goes up, across a
    /// major bump too. An install on a higher number never sees the release as
    /// an update, so a single inversion strands everyone on that version.
    func testFormulaIsMonotonicAcrossAMajorBump() throws {
        let releases = ["0.5.0", "0.5.1", "0.6.0", "0.7.0", "0.7.1", "0.99.99", "1.0.0", "1.0.1", "1.1.0", "2.0.0"]
        let builds = try releases.map { try buildNumber(for: $0) }
        for (index, build) in builds.enumerated().dropFirst() {
            XCTAssertGreaterThan(
                build,
                builds[index - 1],
                "\(releases[index]) (\(build)) must outrank \(releases[index - 1]) (\(builds[index - 1]))"
            )
        }
    }

    // MARK: - Settings validation

    private func settings(feed: String?, key: String?) -> SoftwareUpdateSettings {
        var dict: [String: Any] = [:]
        if let feed { dict["SUFeedURL"] = feed }
        if let key { dict["SUPublicEDKey"] = key }
        return SoftwareUpdateSettings(infoDictionary: dict)
    }

    private let validKey = "W5Jn7EJ/28kZ5Ml4wblCLvlr9N3Ih5pX2fs5SznPA98="

    /// An unbundled `swift run` build has neither key. That is not a failure to
    /// report — it just means the menu item stays disabled.
    func testEmptyInfoDictionaryIsUnconfiguredNotFatal() {
        let settings = SoftwareUpdateSettings(infoDictionary: nil)
        XCTAssertFalse(settings.isConfigured)
        XCTAssertNotNil(settings.unconfiguredReason)
    }

    func testMissingKeyOrFeedIsUnconfigured() {
        XCTAssertFalse(settings(feed: "https://example.com/appcast.xml", key: nil).isConfigured)
        XCTAssertFalse(settings(feed: nil, key: validKey).isConfigured)
        XCTAssertFalse(settings(feed: "", key: validKey).isConfigured)
    }

    /// Sparkle refuses plain http feeds — a feed served over http is a feed
    /// anyone on the path can rewrite. Localhost is the one exception, which is
    /// what makes the offline test in docs/release.md possible.
    func testPlainHTTPIsRejectedExceptOnLocalhost() {
        XCTAssertFalse(settings(feed: "http://example.com/appcast.xml", key: validKey).isConfigured)
        XCTAssertTrue(settings(feed: "http://localhost:8917/appcast.xml", key: validKey).isConfigured)
        XCTAssertTrue(settings(feed: "http://127.0.0.1:8917/appcast.xml", key: validKey).isConfigured)
        XCTAssertTrue(settings(feed: "https://example.com/appcast.xml", key: validKey).isConfigured)
    }

    /// Ed25519 public keys are 32 bytes. A truncated or mistyped one would
    /// otherwise reach Sparkle and fail at download time, long after launch.
    func testPublicKeyMustBe32Base64Bytes() {
        XCTAssertFalse(settings(feed: "https://example.com/a.xml", key: "not base64!!").isConfigured)
        XCTAssertFalse(settings(feed: "https://example.com/a.xml", key: "c2hvcnQ=").isConfigured)
        XCTAssertFalse(settings(feed: "https://example.com/a.xml", key: "").isConfigured)
    }

    // MARK: - Quitting into an install

    func testAnUpdateInstallsOnQuitOnceTheInstallerHasIt() {
        var pending = PendingInstall()
        XCTAssertFalse(pending.installsOnQuit)
        pending.installerHasUpdate()
        XCTAssertTrue(pending.installsOnQuit)
        pending.skipped()
        XCTAssertFalse(pending.installsOnQuit)
    }

    /// A later check that finds nothing, or can't reach the feed, doesn't stop
    /// the installer that waits; an error of its own does.
    func testOnlyInstallerErrorsCallOffTheInstall() {
        for error in [SUError.noUpdateError, .appcastError, .downloadError] {
            var pending = PendingInstall()
            pending.installerHasUpdate()
            pending.failed(code: Int(error.rawValue))
            XCTAssertTrue(pending.installsOnQuit, "\(error)")
        }
        for error in [SUError.unarchivingError, .signatureError, .validationError, .installationError, .installationCanceledError] {
            var pending = PendingInstall()
            pending.installerHasUpdate()
            pending.failed(code: Int(error.rawValue))
            XCTAssertFalse(pending.installsOnQuit, "\(error)")
        }
    }

    /// Sparkle finds its delegate methods by name, so a misspelled one is silent.
    @MainActor
    func testSparkleTellsTheUpdater() {
        let updater = SoftwareUpdater.shared
        for name in ["updater:didExtractUpdate:", "updater:willInstallUpdate:",
                     "updater:userDidMakeChoice:forUpdate:state:", "updater:didAbortWithError:",
                     "versionComparatorForUpdater:"] {
            XCTAssertTrue(updater.responds(to: Selector(name)), name)
        }
    }

    /// Every other quit stays as it was.
    @MainActor
    func testLeavesTheForegroundOnlyToInstallWithSessionsKept() {
        XCTAssertTrue(AppDelegate.leavesForegroundToQuit(installsUpdate: true, keepsSessions: true))
        XCTAssertFalse(AppDelegate.leavesForegroundToQuit(installsUpdate: false, keepsSessions: true))
        XCTAssertFalse(AppDelegate.leavesForegroundToQuit(installsUpdate: true, keepsSessions: false))
        XCTAssertFalse(AppDelegate.leavesForegroundToQuit(installsUpdate: false, keepsSessions: false))
    }

    // MARK: - Automatic install

    /// A bundle whose `Info.plist` was written by the lines of `build-app.sh`
    /// that copy and stamp it, for someone who turned automatic install on.
    /// Its own bundle ID keeps Sparkle off the real Cortland's preferences.
    private func builtBundle(release: Bool) throws -> Bundle {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let script = try String(contentsOf: root.appendingPathComponent("build-app.sh"), encoding: .utf8)
        let start = try XCTUnwrap(script.range(of: "cp \"Info.plist\""))
        let end = try XCTUnwrap(script.range(of: "\nfi\n", range: start.lowerBound..<script.endIndex))

        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("build-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: temp) }
        let app = temp.appendingPathComponent("Cortland.app")
        try FileManager.default.createDirectory(
            at: app.appendingPathComponent("Contents"), withIntermediateDirectories: true)

        let bash = Process()
        bash.executableURL = URL(fileURLWithPath: "/bin/bash")
        bash.arguments = ["-ec", String(script[start.lowerBound..<end.upperBound])]
        bash.currentDirectoryURL = root
        bash.environment = ProcessInfo.processInfo.environment.merging([
            "BUILD_DIR": temp.path, "BUNDLE_NAME": "Cortland.app", "RELEASE": release ? "1" : "0",
        ]) { $1 }
        try bash.run()
        bash.waitUntilExit()
        XCTAssertEqual(bash.terminationStatus, 0)

        let plistURL = app.appendingPathComponent("Contents/Info.plist")
        let plist = try XCTUnwrap(NSMutableDictionary(contentsOf: plistURL))
        if release {
            XCTAssertEqual(plist, NSMutableDictionary(dictionary: try repoInfoPlist), "a release ships Info.plist as it is")
        }
        plist["CFBundleIdentifier"] = "app.cortland.test.\(UUID().uuidString)"
        plist["SUEnableAutomaticChecks"] = true
        plist["SUAutomaticallyUpdate"] = true
        try plist.write(to: plistURL)
        return try XCTUnwrap(Bundle(url: app))
    }

    @MainActor
    private func updater(for bundle: Bundle) -> SPUUpdater {
        SPUUpdater(hostBundle: bundle, applicationBundle: bundle,
                   userDriver: SPUStandardUserDriver(hostBundle: bundle, delegate: nil), delegate: nil)
    }

    @MainActor
    func testAutomaticInstallIsOffForANonReleaseBuild() throws {
        let bundle = try builtBundle(release: false)
        let updater = updater(for: bundle)
        XCTAssertFalse(updater.automaticallyDownloadsUpdates)
        XCTAssertFalse(updater.allowsAutomaticUpdates, "the update window must not offer it either")

        // Checks go on, by hand and on schedule, and each build keeps its own version.
        XCTAssertTrue(updater.automaticallyChecksForUpdates)
        XCTAssertTrue(SoftwareUpdateSettings(infoDictionary: bundle.infoDictionary).isConfigured)
        XCTAssertNotEqual(bundle.infoDictionary?["CFBundleVersion"] as? String,
                          try repoInfoPlist["CFBundleVersion"] as? String)
    }

    @MainActor
    func testAutomaticInstallIsUnchangedForAReleaseBuild() throws {
        let updater = updater(for: try builtBundle(release: true))
        XCTAssertTrue(updater.automaticallyDownloadsUpdates)
        XCTAssertTrue(updater.allowsAutomaticUpdates)
    }

    /// Runs the lines of `install.sh` that deal with a staged update, for this
    /// build, with a `launchctl` that has the job and only writes down its calls.
    private func launchctlCalls(installing bundle: Bundle) throws -> [String] {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let script = try String(contentsOf: root.appendingPathComponent("install.sh"), encoding: .utf8)
        let start = try XCTUnwrap(script.range(of: "NEW_PLIST="))
        let end = try XCTUnwrap(script.range(of: "\nfi\n", range: start.lowerBound..<script.endIndex))

        let temp = bundle.bundleURL.deletingLastPathComponent()
        let stub = temp.appendingPathComponent("launchctl"), calls = temp.appendingPathComponent("calls")
        try "#!/bin/bash\necho \"$*\" >> \"$CALLS\"\n".write(to: stub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
        try "".write(to: calls, atomically: true, encoding: .utf8)

        let bash = Process()
        bash.executableURL = URL(fileURLWithPath: "/bin/bash")
        bash.arguments = ["-ec", String(script[start.lowerBound..<end.upperBound])]
        bash.environment = ["PATH": "\(temp.path):/usr/bin:/bin", "CALLS": calls.path,
                            "BUILD_DIR": temp.path, "APP_NAME": "Cortland.app"]
        try bash.run()
        bash.waitUntilExit()
        XCTAssertEqual(bash.terminationStatus, 0)
        return try String(contentsOf: calls, encoding: .utf8).split(separator: "\n").map(String.init)
    }

    func testInstallingANonReleaseBuildStopsAStagedUpdate() throws {
        let bundle = try builtBundle(release: false)
        let job = "gui/\(getuid())/\(try XCTUnwrap(bundle.bundleIdentifier))-sparkle-updater"
        XCTAssertEqual(try launchctlCalls(installing: bundle), ["print \(job)", "bootout \(job)"])
    }

    func testInstallingAReleaseBuildLeavesAStagedUpdateBe() throws {
        XCTAssertEqual(try launchctlCalls(installing: try builtBundle(release: true)), [])
    }

    // MARK: - What gets offered

    /// What a check finds for an app stamped `build` at `shortVersion`, in a feed
    /// holding these releases: Sparkle's own check, with the comparator the app
    /// gives it. The feed is served from this process, to this machine only.
    @MainActor
    private func offered(to shortVersion: String, build: String,
                         releases: [String]) async throws -> OfferProbe {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("offer-\(UUID().uuidString)")
        let app = temp.appendingPathComponent("Cortland.app")
        try FileManager.default.createDirectory(
            at: app.appendingPathComponent("Contents"), withIntermediateDirectories: true)

        let items = try releases.map { release in
            """
            <item>
                <title>\(release)</title>
                <sparkle:version>\(try buildNumber(for: release))</sparkle:version>
                <sparkle:shortVersionString>\(release)</sparkle:shortVersionString>
                <enclosure url="https://example.invalid/\(release).dmg" length="1" type="application/octet-stream" sparkle:edSignature="\(Data(count: 64).base64EncodedString())"/>
            </item>
            """
        }
        let server = try await serve("""
        <?xml version="1.0"?>
        <rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">
        <channel>\(items.joined())</channel></rss>
        """)
        let feed = try XCTUnwrap(URL(string: "http://127.0.0.1:\(try XCTUnwrap(server.port).rawValue)/appcast.xml"))

        var plist = try repoInfoPlist
        // One ID for every run: the empty preferences file outlives the test.
        let identifier = "app.cortland.test.offer"
        UserDefaults.standard.removePersistentDomain(forName: identifier)
        plist["CFBundleIdentifier"] = identifier
        plist["CFBundleShortVersionString"] = shortVersion
        plist["CFBundleVersion"] = build
        plist["SUEnableAutomaticChecks"] = false
        try (plist as NSDictionary).write(to: app.appendingPathComponent("Contents/Info.plist"))
        addTeardownBlock {
            UserDefaults.standard.removePersistentDomain(forName: identifier)
            try? FileManager.default.removeItem(at: temp)
        }

        let bundle = try XCTUnwrap(Bundle(url: app))
        let probe = OfferProbe(feed: feed, finished: expectation(description: "\(shortVersion) (\(build))"))
        let updater = SPUUpdater(hostBundle: bundle, applicationBundle: bundle,
                                 userDriver: SPUStandardUserDriver(hostBundle: bundle, delegate: nil),
                                 delegate: probe)
        try updater.start()
        updater.checkForUpdateInformation()
        await fulfillment(of: [probe.finished], timeout: 20)
        return probe
    }

    /// Answers every request on a free loopback port with `body`.
    @MainActor
    private func serve(_ body: String) async throws -> NWListener {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let response = Data("HTTP/1.1 200 OK\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)".utf8)
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { _, _, _, _ in
                connection.send(content: response, isComplete: true,
                                completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        let ready = expectation(description: "listening")
        listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        listener.start(queue: .global())
        addTeardownBlock { listener.cancel() }
        await fulfillment(of: [ready], timeout: 5)
        return listener
    }

    @MainActor
    func testASourceBuildIsNotOfferedTheReleaseItWasBuiltFromOrAnOlderOne() async throws {
        // A commit can be all digits, above or below the release numbers.
        for build in ["e6b9da3", "e6b9da3-20261227173000", "0032451", "4512345"] {
            let same = try await offered(to: "1.1.1", build: build, releases: ["1.1.1"])
            XCTAssertNil(same.found, build)
            // Sparkle's "You’re up to date!", as Check for Updates… shows it.
            XCTAssertEqual(same.notFoundReason, .onLatestVersion, build)

            let older = try await offered(to: "1.1.1", build: build, releases: ["1.1.0"])
            XCTAssertNil(older.found, build)
            XCTAssertEqual(older.notFoundReason, .onNewerThanLatestVersion, build)
        }
    }

    @MainActor
    func testASourceBuildIsOfferedAHigherRelease() async throws {
        for build in ["e6b9da3", "4512345"] {
            let probe = try await offered(to: "1.1.1", build: build, releases: ["1.1.0", "1.1.1", "1.1.2"])
            XCTAssertEqual(probe.found, "10102", build)
        }
    }

    @MainActor
    func testAReleaseBuildIsOfferedWhatItWasBefore() async throws {
        let newer = try await offered(to: "1.1.1", build: "10101", releases: ["1.1.1", "1.1.2"])
        XCTAssertEqual(newer.found, "10102")
        let same = try await offered(to: "1.1.1", build: "10101", releases: ["1.1.1"])
        XCTAssertNil(same.found)
        XCTAssertNil(SourceBuildVersionComparator(
            infoDictionary: ["CFBundleShortVersionString": "1.1.1", "CFBundleVersion": "10101"]))
    }

    // MARK: - Appcast shape

    /// A golden copy of what `scripts/make-appcast.sh` emits, captured from a
    /// real run. It pins the four things a shipped build actually needs: the
    /// build number to compare, the URL to fetch, the signature to verify it
    /// with, and a length Sparkle checks the download against.
    private let sampleAppcast = """
    <?xml version="1.0" standalone="yes"?>
    <rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">
        <channel>
            <title>Cortland</title>
            <item>
                <title>0.5.0</title>
                <pubDate>Fri, 24 Jul 2026 10:10:30 -0400</pubDate>
                <link>https://github.com/rodgtr1/cortland</link>
                <sparkle:fullReleaseNotesLink>https://github.com/rodgtr1/cortland/blob/main/CHANGELOG.md</sparkle:fullReleaseNotesLink>
                <sparkle:version>500</sparkle:version>
                <sparkle:shortVersionString>0.5.0</sparkle:shortVersionString>
                <sparkle:minimumSystemVersion>13.0</sparkle:minimumSystemVersion>
                <sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>
                <enclosure url="https://github.com/rodgtr1/cortland/releases/download/v0.5.0/Cortland-0.5.0.dmg" length="5563672" type="application/octet-stream" sparkle:edSignature="Gboniq0gADamVJAbS9wqB+LJSZGvax7sGbdKtDv2mjs8O1fh1S9bVuxHQQkl286jBd0IepkoWhkkrM/FEIWtDA=="/>
            </item>
        </channel>
    </rss>
    """

    func testGeneratedAppcastCarriesEverythingAnUpdateNeeds() throws {
        let item = try XCTUnwrap(AppcastProbe.parseFirstItem(sampleAppcast))

        XCTAssertEqual(item.version, "500")
        XCTAssertEqual(item.shortVersion, "0.5.0")
        XCTAssertEqual(item.minimumSystemVersion, "13.0")
        XCTAssertEqual(item.length, 5563672)

        // The enclosure has to sit under the release tag matching its version,
        // or the feed points at an asset that release never carried.
        XCTAssertEqual(
            item.enclosureURL,
            "https://github.com/rodgtr1/cortland/releases/download/v0.5.0/Cortland-0.5.0.dmg"
        )

        // An unsigned item is one every client refuses; make-appcast.sh fails
        // the build over it, and this pins what it is checking for.
        let signature = try XCTUnwrap(item.edSignature)
        let decoded = try XCTUnwrap(Data(base64Encoded: signature))
        XCTAssertEqual(decoded.count, 64, "Ed25519 signatures are 64 bytes")
    }

    func testAppcastWithoutSignatureIsRecognisedAsUnusable() throws {
        let unsigned = sampleAppcast.replacingOccurrences(
            of: #" sparkle:edSignature="Gboniq0gADamVJAbS9wqB+LJSZGvax7sGbdKtDv2mjs8O1fh1S9bVuxHQQkl286jBd0IepkoWhkkrM/FEIWtDA==""#,
            with: ""
        )
        let item = try XCTUnwrap(AppcastProbe.parseFirstItem(unsigned))
        XCTAssertNil(item.edSignature)
        XCTAssertEqual(item.version, "500", "the rest of the item still parses")
    }
}

/// Gives Sparkle the app's comparator and a feed on disk, and notes what a
/// check came to.
@MainActor
private final class OfferProbe: NSObject, SPUUpdaterDelegate {
    let feed: URL
    let finished: XCTestExpectation
    private(set) var found: String?
    private(set) var notFoundReason: SPUNoUpdateFoundReason?

    init(feed: URL, finished: XCTestExpectation) {
        self.feed = feed
        self.finished = finished
    }

    func feedURLString(for updater: SPUUpdater) -> String? { feed.absoluteString }

    func versionComparator(for updater: SPUUpdater) -> (any SUVersionComparison)? {
        SoftwareUpdater.shared.versionComparator(for: updater)
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        found = item.versionString
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: any Error) {
        let reason = (error as NSError).userInfo[SPUNoUpdateFoundReasonKey] as? NSNumber
        notFoundReason = reason.flatMap { SPUNoUpdateFoundReason(rawValue: OSStatus($0.intValue)) }
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        finished.fulfill()
    }
}

/// Minimal appcast reader for the tests above. Sparkle does the real parsing at
/// runtime; this exists only to assert on what our own generator wrote.
private enum AppcastProbe {
    struct Item {
        var version: String?
        var shortVersion: String?
        var minimumSystemVersion: String?
        var enclosureURL: String?
        var edSignature: String?
        var length: Int?
    }

    static func parseFirstItem(_ xml: String) -> Item? {
        let parser = XMLParser(data: Data(xml.utf8))
        let delegate = Collector()
        parser.delegate = delegate
        guard parser.parse(), delegate.sawItem else { return nil }
        return delegate.item
    }

    private final class Collector: NSObject, XMLParserDelegate {
        var item = Item()
        var sawItem = false
        private var element = ""
        private var text = ""

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes: [String: String]) {
            element = qName ?? elementName
            text = ""
            if element == "item" { sawItem = true }
            if element == "enclosure" {
                item.enclosureURL = attributes["url"]
                item.edSignature = attributes["sparkle:edSignature"]
                item.length = attributes["length"].flatMap(Int.init)
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            text += string
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            switch qName ?? elementName {
            case "sparkle:version": item.version = value
            case "sparkle:shortVersionString": item.shortVersion = value
            case "sparkle:minimumSystemVersion": item.minimumSystemVersion = value
            default: break
            }
            text = ""
        }
    }
}
