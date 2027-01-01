import TOMLKit
import XCTest
@testable import Cortland
@testable import cortlandd

/// `[queue]` in config.toml: on unless turned off, and its keys read one by
/// one so a wrong type leaves that key out rather than the whole config.
@MainActor
final class QueueConfigTests: XCTestCase {
    /// The default config file, written once.
    private static let defaultText: String = {
        let path = "/tmp/cortland-queue-config-\(UUID().uuidString.prefix(8)).toml"
        defer { try? FileManager.default.removeItem(atPath: path) }
        _ = MainActor.assumeIsolated { Config.load(from: path) }
        return (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
    }()

    /// The default file with `queue` as its [queue] section.
    private func decode(_ queue: String) throws -> Config {
        var lines: [Substring] = []
        var inQueue = false
        for line in Self.defaultText.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("[") { inQueue = line.hasPrefix("[queue]") }
            if !inQueue { lines.append(line) }
        }
        let toml = lines.joined(separator: "\n") + "\n" + queue
        return try TOMLDecoder().decode(Config.self, from: try TOMLTable(string: toml))
    }

    func testTheQueueIsOnUnlessTurnedOff() throws {
        XCTAssertTrue(Config().queueEnabled)
        XCTAssertTrue(try decode("").queueEnabled)
        XCTAssertTrue(try decode("[queue]\nenabled = true\n").queueEnabled)
        XCTAssertFalse(try decode("[queue]\nenabled = false\n").queueEnabled)
    }

    func testItsKeysAreRead() throws {
        let q = try XCTUnwrap(try decode("""
        [queue]
        enabled = true
        max_running = 3
        heavy_checks = 1
        check_wait = "10m"
        worker = "claude --model opus"
        reviewer = "codex"
        review = "send_back"
        lead_timeout = "30m"
        idle_timeout = "1h"
        timeout = "2h"
        retain_days = 14
        auto_resume = 2
        max_review_rounds = 3
        followups = "ask"
        """).queue)
        XCTAssertEqual(q.maxRunning, 3)
        XCTAssertEqual(q.heavyChecks, 1)
        XCTAssertEqual(q.checkWait, "10m")
        XCTAssertEqual(q.worker, "claude --model opus")
        XCTAssertEqual(q.reviewer, "codex")
        XCTAssertEqual(q.review, "send_back")
        XCTAssertEqual(q.leadTimeout, "30m")
        XCTAssertEqual(q.idleTimeout, "1h")
        XCTAssertEqual(q.timeout, "2h")
        XCTAssertEqual(q.retainDays, 14)
        XCTAssertEqual(q.autoResume, 2)
        XCTAssertEqual(q.maxReviewRounds, 3)
        XCTAssertEqual(q.followups, "ask")
        XCTAssertEqual(try decode("[queue]\ncheck_wait = 600\n").queue?.checkWait, "600")
    }

    func testAWrongTypeLeavesOnlyThatKeyOut() throws {
        let q = try XCTUnwrap(try decode("[queue]\nenabled = false\nmax_running = \"lots\"\nworker = \"codex\"\n").queue)
        XCTAssertFalse(q.enabled)
        XCTAssertNil(q.maxRunning)
        XCTAssertEqual(q.worker, "codex")
    }

    func testTheDefaultConfigTurnsItOn() throws {
        XCTAssertTrue(Self.defaultText.contains("\n[queue]\n"), Self.defaultText)
        let config = try TOMLDecoder().decode(Config.self, from: try TOMLTable(string: Self.defaultText))
        XCTAssertEqual(config.queue?.enabled, true)
    }

    /// Every key is in the default file, with what cortlandd uses without it.
    func testConfigQueueDefaults() throws {
        let written = try XCTUnwrap(try TOMLTable(string: Self.defaultText)["queue"]?.table)
        // A config without [queue] gives cortlandd's own defaults.
        let path = NSTemporaryDirectory() + "queue-defaults-\(UUID().uuidString).toml"
        defer { try? FileManager.default.removeItem(atPath: path) }
        try "".write(toFile: path, atomically: true, encoding: .utf8)
        let server = DaemonServer(configuration: .init(socketPath: "", replayBytes: 0, exitedTTL: 0, idleTimeout: 0))
        defer { close(server.kq) }
        server.loadConfig(from: path)
        let used = server.queueSettings

        let texts: [QueueConfig.CodingKeys: String] = [
            .worker: used.worker, .reviewer: used.reviewer, .review: used.review,
            .followups: used.followupsReady ? "ready" : "draft",
            .leadTimeout: used.leadTimeout, .idleTimeout: used.idleTimeout, .timeout: used.timeout,
            .checkWait: "1h",
        ]
        let numbers: [QueueConfig.CodingKeys: Int] = [
            .maxRunning: used.maxRunning, .maxReviewRounds: used.maxReviewRounds, .autoResume: used.autoResume,
            .retainDays: used.retainDays, .heavyChecks: server.checkGate.limit,
        ]
        XCTAssertEqual(server.checkGate.maxWaitMs, DaemonServer.checkWaitSeconds("1h") * 1000)

        let known = QueueConfig.CodingKeys.allCases
        XCTAssertEqual(Set(written.keys), Set(known.map(\.rawValue)))
        for key in known {
            // By type too: a number written as a string would be ignored.
            let value = written[key.rawValue]
            if key == .enabled {
                XCTAssertEqual(value?.bool, server.queueEnabled)
            } else if let text = texts[key] {
                XCTAssertEqual(value?.string, text, key.rawValue)
            } else {
                XCTAssertEqual(value?.int, try XCTUnwrap(numbers[key], key.rawValue), key.rawValue)
            }
        }
    }

    /// `[queue] all_repos` was the switch between this repository and all.
    func test_oldAllReposSettingChangesNothing() throws {
        let path = NSTemporaryDirectory() + "queue-old-key-\(UUID().uuidString).toml"
        defer { try? FileManager.default.removeItem(atPath: path) }
        XCTAssertFalse(Self.defaultText.contains("all_repos"))
        for old in ["true", "false"] {
            let text = "# mine\n[queue]\nenabled = true\nall_repos = \(old)\nmax_running = 3 # three\n"
            try text.write(toFile: path, atomically: true, encoding: .utf8)
            var config = Config.load(from: path)
            XCTAssertFalse(config.loadDidFail)
            XCTAssertEqual(config.queue, try decode("[queue]\nmax_running = 3\n").queue)
            config.queue?.maxRunning = 4
            config.save(to: path)
            XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), text.replacingOccurrences(of: "= 3", with: "= 4"),
                           "the old key stays as it was")
        }
    }
}
