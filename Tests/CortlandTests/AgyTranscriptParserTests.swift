import XCTest
@testable import CortlandTelemetryCore

/// `cortland-telemetry agy`: token usage from agy's transcript_full.jsonl.
final class AgyTranscriptParserTests: XCTestCase {
    private let fixture = """
    {"step_index":0,"type":"USER_INPUT","source":"USER_EXPLICIT","content":"<USER_REQUEST>fix it</USER_REQUEST>"}
    {"step_index":1,"type":"USER_INPUT","source":"SYSTEM_INJECTED","content":"rules"}
    {"step_index":2,"type":"PLANNER_RESPONSE","model":"gemini-4-neon","input_tokens":1000,"cache_read_tokens":0,"output_tokens":50}
    {"step_index":3,"type":"RUN_COMMAND","status":"DONE"}
    {"step_index":4,"type":"PLANNER_RESPONSE","model":"gemini-4-neon","input_tokens":200,"cache_read_tokens":1000,"output_tokens":30}
    {"step_index":0,"type":"USER_INPUT","source":"USER_EXPLICIT","content":"<USER_REQUEST>fix it</USER_REQUEST>"}
    """

    func testCountsPromptsAndModelCallsOncePerStep() {
        let usage = AgyTranscriptParser.aggregate(jsonl: fixture)
        XCTAssertEqual(usage.userPrompts, 1)
        XCTAssertEqual(usage.assistantResponses, 2)
        XCTAssertEqual(usage.model, "gemini-4-neon")
        XCTAssertEqual(usage.inputTokens, 1200)
        XCTAssertEqual(usage.cacheReadTokens, 1000)
        XCTAssertEqual(usage.outputTokens, 80)
        // The last call's input footprint.
        XCTAssertEqual(usage.contextTokens, 1200)
    }

    func testARewrittenStepReplacesItsEarlierCounts() {
        let jsonl = """
        {"step_index":1,"type":"PLANNER_RESPONSE","status":"RUNNING","model":"gemini-4-neon","input_tokens":100,"cache_read_tokens":0,"output_tokens":0}
        {"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","model":"gemini-4-neon","input_tokens":120,"cache_read_tokens":500,"output_tokens":40}
        """
        let usage = AgyTranscriptParser.aggregate(jsonl: jsonl)
        XCTAssertEqual(usage.assistantResponses, 1)
        XCTAssertEqual(usage.inputTokens, 120)
        XCTAssertEqual(usage.cacheReadTokens, 500)
        XCTAssertEqual(usage.outputTokens, 40)
        XCTAssertEqual(usage.contextTokens, 620)
    }

    func testAStepWithoutAnIndexCountsEveryTime() {
        let jsonl = """
        {"type":"PLANNER_RESPONSE","input_tokens":10,"output_tokens":1}
        {"type":"PLANNER_RESPONSE","input_tokens":10,"output_tokens":1}
        """
        let usage = AgyTranscriptParser.aggregate(jsonl: jsonl)
        XCTAssertEqual(usage.assistantResponses, 2)
        XCTAssertEqual(usage.inputTokens, 20)
    }

    func testAPlannerStepWithoutUsageIsSkipped() {
        let usage = AgyTranscriptParser.aggregate(jsonl: #"{"step_index":2,"type":"PLANNER_RESPONSE","content":"thinking"}"#)
        XCTAssertEqual(usage.assistantResponses, 0)
    }

    func testANullInputTokenCountIsNotABilledCall() {
        let usage = AgyTranscriptParser.aggregate(jsonl: #"{"step_index":2,"type":"PLANNER_RESPONSE","input_tokens":null,"output_tokens":null}"#)
        XCTAssertEqual(usage.assistantResponses, 0)
        XCTAssertEqual(usage.contextTokens, 0)
    }

    func testFileEntryPointMatchesTheStringOne() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("agy-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(fixture.utf8).write(to: url)
        XCTAssertEqual(AgyTranscriptParser.aggregate(contentsOfFile: url.path), AgyTranscriptParser.aggregate(jsonl: fixture))
        XCTAssertNil(AgyTranscriptParser.aggregate(contentsOfFile: url.path + ".missing"))
    }

    func testGeminiModelsGetTheMillionTokenWindow() {
        XCTAssertEqual(ContextWindow.tokens(forModel: "gemini-4-neon", occupancy: 10), ContextWindow.extended)
        XCTAssertEqual(ContextWindow.tokens(forModel: "gpt-5", occupancy: 10), ContextWindow.standard)
        XCTAssertEqual(AgyTranscriptParser.aggregate(jsonl: fixture).contextWindow(), ContextWindow.extended)
    }
}
