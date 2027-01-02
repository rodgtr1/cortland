import XCTest
import TOMLKit
@testable import Cortland
@testable import cortlandd
import CortlandTelemetryCore

@MainActor
final class TelemetryConfigTests: XCTestCase {
    private func telemetry(from toml: String) throws -> TelemetryConfig {
        try TOMLDecoder().decode(TelemetryConfig.self, from: try TOMLTable(string: toml))
    }

    func testResolvedRatesOverrideDefaultsButKeepOthers() throws {
        let config = try telemetry(from: """
        [rates."claude-opus-4-8"]
        input = 7.0
        output = 30.0
        """)
        let rates = config.resolvedRates()
        XCTAssertEqual(rates["claude-opus-4-8"], TelemetryRate(inputPerMTok: 7, outputPerMTok: 30))
        // Models not overridden keep their built-in default.
        XCTAssertEqual(rates["claude-haiku-4-5"], TelemetryRate(inputPerMTok: 1, outputPerMTok: 5))
    }

    func testNewModelAddsToRateCard() throws {
        let config = try telemetry(from: """
        [rates."acme-1"]
        input = 2.0
        output = 8.0
        """)
        XCTAssertEqual(config.resolvedRates()["acme-1"], TelemetryRate(inputPerMTok: 2, outputPerMTok: 8))
    }

    func testMissingSectionFallsBackToDefaults() throws {
        let config = try telemetry(from: "")
        XCTAssertTrue(config.rates.isEmpty)
        XCTAssertEqual(config.resolvedRates()["claude-opus-4-8"], TelemetryRate(inputPerMTok: 5, outputPerMTok: 25))
    }

    func testDefaultConfigHasEmptyTelemetryRates() {
        XCTAssertEqual(Config().telemetry?.rates.isEmpty, true)
    }

    /// `cache_read` as written, and what a million cache reads then cost
    /// with an input price of 4.
    private let cacheReads: [(line: String, price: Double?, cost: Double)] = [
        ("cache_read = 1", 1, 1),
        ("cache_read = 0.25", 0.25, 0.25),
        ("cache_read = 0", 0, 0),
        ("", nil, 0.4),
        ("cache_read = \"0.25\"", nil, 0.4),
    ]

    private func entry(_ model: String, _ cacheRead: String) -> String {
        "[telemetry.rates.\"\(model)\"]\ninput = 4\noutput = 20.5\n\(cacheRead)\n"
    }

    func testACacheReadPriceIsUsedAndABadOneCostsATenthOfTheInput() throws {
        // claude-opus-5-5 has a built-in cache_read, which an entry doesn't keep.
        XCTAssertNotNil(TelemetryRates.defaults["claude-opus-5-5"]?.cacheReadPerMTok)
        for model in ["acme-1", "claude-opus-5-5"] {
            for (line, price, cost) in cacheReads {
                let what = "\(model): \(line)"
                let rates = try XCTUnwrap(Config.decode(entry(model, line)).value.telemetry).resolvedRates()
                XCTAssertEqual(rates[model], TelemetryRate(inputPerMTok: 4, outputPerMTok: 20.5, cacheReadPerMTok: price), what)
                let usage = TranscriptUsage(model: model, cacheReadTokens: 1_000_000)
                XCTAssertEqual(try XCTUnwrap(usage.estimatedCostUSD(rates: rates)), cost, accuracy: 1e-9, what)
            }
        }
    }

    func testTheAppAndCortlanddReadTheSameRates() throws {
        let path = NSTemporaryDirectory() + "telemetry-rates-\(UUID().uuidString).toml"
        defer { try? FileManager.default.removeItem(atPath: path) }
        var text = entry("claude-opus-5-5", "")
        for (i, cacheRead) in cacheReads.enumerated() { text += entry("acme-\(i)", cacheRead.line) }
        try text.write(toFile: path, atomically: true, encoding: .utf8)

        let config = Config.load(from: path)
        XCTAssertFalse(config.loadDidFail)
        let server = DaemonServer(configuration: .init(socketPath: "", replayBytes: 0, exitedTTL: 0, idleTimeout: 0))
        defer { close(server.kq) }
        server.loadConfig(from: path)
        XCTAssertEqual(server.telemetryRates.count, TelemetryRates.defaults.count + cacheReads.count)
        XCTAssertEqual(config.telemetry?.resolvedRates(), server.telemetryRates)
    }
}
