import XCTest
@testable import GlassesCore

final class ClaudeRequestTests: XCTestCase {
    private func decode(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testHeadersAndEndpoint() throws {
        let request = try ClaudeRequestBuilder.urlRequest(question: "hi", image: nil, config: Fixtures.config, silent: false)
        XCTAssertEqual(request.url, ClaudeConfig.messagesURL)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-api-key"), "test-key-not-real")
        XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-version"), "2026-10-21")
        XCTAssertEqual(request.value(forHTTPHeaderField: "content-type"), "application/json")
        XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-beta"), ClaudeConfig.fallbackBeta)
    }

    func testBodyPutsImageBeforeQuestion() throws {
        let body = try decode(ClaudeRequestBuilder.body(question: "What am I looking at?", image: Fixtures.image, config: Fixtures.config, silent: false))
        XCTAssertEqual(body["model"] as? String, "claude-opus-5-5")
        XCTAssertEqual(body["max_tokens"] as? Int, 16000)
        XCTAssertEqual((body["output_config"] as? [String: Any])?["effort"] as? String, "low")
        XCTAssertEqual(body["fallbacks"] as? String, "default")
        XCTAssertNil(body["thinking"], "Opus 5.5 rejects disabled thinking; leave the field out")
        XCTAssertNil(body["temperature"], "sampling params are rejected on this API version")

        let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(messages[0]["role"] as? String, "user")
        let content = try XCTUnwrap(messages[0]["content"] as? [[String: Any]])
        XCTAssertEqual(content.map { $0["type"] as? String }, ["image", "text"])

        let source = try XCTUnwrap(content[0]["source"] as? [String: Any])
        XCTAssertEqual(source["type"] as? String, "base64")
        XCTAssertEqual(source["media_type"] as? String, "image/jpeg")
        XCTAssertEqual(source["data"] as? String, Fixtures.image.data.base64EncodedString())
        XCTAssertFalse((source["data"] as? String ?? "\n").contains("\n"), "base64 must have no line breaks")
        XCTAssertEqual(content[1]["text"] as? String, "What am I looking at?")
    }

    func testTextOnlyWhenNoImage() throws {
        let body = try decode(ClaudeRequestBuilder.body(question: "hello", image: nil, config: Fixtures.config, silent: false))
        let content = try XCTUnwrap((body["messages"] as? [[String: Any]])?.first?["content"] as? [[String: Any]])
        XCTAssertEqual(content.map { $0["type"] as? String }, ["text"])
    }

    func testSilentModeUsesScreenPrompt() throws {
        let voice = try decode(ClaudeRequestBuilder.body(question: "q", image: nil, config: Fixtures.config, silent: false))
        let silent = try decode(ClaudeRequestBuilder.body(question: "q", image: nil, config: Fixtures.config, silent: true))
        XCTAssertEqual(voice["system"] as? String, ClaudeRequestBuilder.voicePrompt)
        XCTAssertEqual(silent["system"] as? String, ClaudeRequestBuilder.silentPrompt)
    }

    func testNoFallbacksForModelsWithoutServerSideFallback() throws {
        var config = Fixtures.config
        config.model = "claude-haiku-5-5"
        let body = try decode(ClaudeRequestBuilder.body(question: "q", image: nil, config: config, silent: false))
        XCTAssertNil(body["fallbacks"])
        let request = try ClaudeRequestBuilder.urlRequest(question: "q", image: nil, config: config, silent: false)
        XCTAssertNil(request.value(forHTTPHeaderField: "anthropic-beta"))
    }
}
