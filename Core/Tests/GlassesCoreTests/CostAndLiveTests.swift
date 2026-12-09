import XCTest
@testable import GlassesCore

final class CostEstimatorTests: XCTestCase {
    func testOpusQuestionCost() throws {
        let cost = try XCTUnwrap(CostEstimator.cost(model: "claude-opus-5-5", inputTokens: 2_000, outputTokens: 500))
        XCTAssertEqual(cost, 0.018, accuracy: 0.000_001) // 2000*4/1M + 500*20/1M
    }

    func testUnknownModel() {
        XCTAssertNil(CostEstimator.cost(model: "made-up", inputTokens: 1, outputTokens: 1))
    }

    func testImageTokensScaleDownLargePhotos() {
        XCTAssertEqual(CostEstimator.imageTokens(width: 750, height: 1), 1)
        // 4032x3024 full sensor photo scales to 1568x1176 -> ~2459 tokens
        XCTAssertEqual(CostEstimator.imageTokens(width: 4032, height: 3024), 2459)
        XCTAssertEqual(CostEstimator.imageTokens(width: 0, height: 100), 0)
    }
}

/// Hits the real API. Skipped unless RUN_LIVE_CLAUDE=1 and ANTHROPIC_API_KEY are set,
/// because every run costs real money (about a cent).
final class LiveClaudeTests: XCTestCase {
    func testLiveImageQuestion() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["RUN_LIVE_CLAUDE"] == "1", let key = env["ANTHROPIC_API_KEY"], !key.isEmpty else {
            throw XCTSkip("live test disabled (set RUN_LIVE_CLAUDE=1 and ANTHROPIC_API_KEY)")
        }
        // 1x1 white PNG.
        let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII="))
        let client = ClaudeClient(config: ClaudeConfig(apiKey: key, model: env["CLAUDE_MODEL"] ?? ClaudeConfig.defaultModel))
        let answer = try await client.ask(question: "What color is this image? One word.", image: ImageInput(data: png, mediaType: "image/png"), silent: true)
        XCTAssertFalse(answer.text.isEmpty)
        print("LIVE ANSWER: \(answer.text) | in \(answer.inputTokens) out \(answer.outputTokens) | model \(answer.model ?? "?")")
    }
}
