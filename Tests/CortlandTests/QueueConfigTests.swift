import TOMLKit
import XCTest
@testable import Cortland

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
        XCTAssertTrue(Self.defaultText.contains("\n# retain_days = 14\n"), "the key and its default, commented out")
        XCTAssertNil(config.queue?.retainDays)
    }

    func testAllReposIsOffUnlessTheFileSaysSo() throws {
        XCTAssertFalse(Config().queueAllRepos)
        XCTAssertFalse(try decode("").queueAllRepos)
        XCTAssertFalse(try decode("[queue]\nenabled = true\n").queueAllRepos)
        XCTAssertTrue(try decode("[queue]\nall_repos = true\n").queueAllRepos)
        XCTAssertTrue(Self.defaultText.contains("\nall_repos = false\n"))
    }

    /// The switch saves in place, in a file without the key and in one without [queue].
    func testTheSwitchSavesItsKeyAlone() throws {
        let path = NSTemporaryDirectory() + "queue-scope-\(UUID().uuidString).toml"
        defer { try? FileManager.default.removeItem(atPath: path) }
        for text in ["# mine\n[queue]\nmax_running = 3 # three\n", "# mine\n[font]\nsize = 15\n"] {
            try text.write(toFile: path, atomically: true, encoding: .utf8)
            let scope = QueueScope(configPath: path)
            scope.take(Config.load(from: path))
            XCTAssertFalse(scope.all)
            XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), text, "reading it changes nothing")
            scope.set(true)
            let saved = try String(contentsOfFile: path, encoding: .utf8)
            XCTAssertTrue(Config.load(from: path).queueAllRepos, saved)
            let kept = saved.split(separator: "\n").filter { !$0.contains("all_repos") && $0 != "[queue]" }
            XCTAssertEqual(kept, text.split(separator: "\n").filter { $0 != "[queue]" }, saved)
        }
    }
}
