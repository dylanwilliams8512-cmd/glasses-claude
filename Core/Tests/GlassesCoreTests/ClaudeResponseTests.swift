import XCTest
@testable import GlassesCore

final class ClaudeResponseTests: XCTestCase {
    func testReadsTextAndSkipsThinking() throws {
        let answer = try ClaudeResponseParser.parse(status: 200, data: Fixtures.success(text: "  A red stop sign.  "))
        XCTAssertEqual(answer.text, "A red stop sign.")
        XCTAssertEqual(answer.model, "claude-opus-5-5")
        XCTAssertEqual(answer.inputTokens, 1500)
        XCTAssertEqual(answer.outputTokens, 120)
    }

    func testJoinsMultipleTextBlocks() throws {
        let data = Fixtures.json([
            "content": [["type": "text", "text": "Part one. "], ["type": "text", "text": "Part two."]],
            "stop_reason": "end_turn",
            "usage": ["input_tokens": 10, "output_tokens": 5],
        ])
        XCTAssertEqual(try ClaudeResponseParser.parse(status: 200, data: data).text, "Part one. Part two.")
    }

    func testRefusal() {
        let data = Fixtures.json([
            "content": [],
            "stop_reason": "refusal",
            "stop_details": ["type": "refusal", "category": "cyber", "explanation": "x"],
        ])
        XCTAssertThrowsError(try ClaudeResponseParser.parse(status: 200, data: data)) { error in
            XCTAssertEqual(error as? ClaudeError, .refused(category: "cyber"))
        }
    }

    func testMaxTokensKeepsPartialText() {
        let data = Fixtures.json(["content": [["type": "text", "text": "It's a"]], "stop_reason": "max_tokens"])
        XCTAssertThrowsError(try ClaudeResponseParser.parse(status: 200, data: data)) { error in
            XCTAssertEqual(error as? ClaudeError, .truncated(partial: "It's a"))
        }
    }

    func testEmptyAnswer() {
        let data = Fixtures.json(["content": [["type": "thinking", "thinking": ""]], "stop_reason": "end_turn"])
        XCTAssertThrowsError(try ClaudeResponseParser.parse(status: 200, data: data)) { error in
            XCTAssertEqual(error as? ClaudeError, .emptyResponse)
        }
    }

    func testHTTPErrorCarriesTypeAndMessage() {
        XCTAssertThrowsError(try ClaudeResponseParser.parse(status: 401, data: Fixtures.error(type: "authentication_error", message: "invalid x-api-key"))) { error in
            XCTAssertEqual(error as? ClaudeError, .http(status: 401, type: "authentication_error", message: "invalid x-api-key"))
            XCTAssertEqual((error as? ClaudeError)?.userMessage, "The API key was rejected.")
        }
    }

    func testNonJSONSuccessIsDecodingError() {
        XCTAssertThrowsError(try ClaudeResponseParser.parse(status: 200, data: Data("<html>".utf8))) { error in
            guard case .decoding = error as? ClaudeError else { return XCTFail("expected decoding error, got \(error)") }
        }
    }

    func testUserMessagesNeverEchoTheKey() {
        let errors: [ClaudeError] = [.missingAPIKey, .http(status: 401, type: nil, message: nil), .transport("x"), .emptyResponse]
        for error in errors {
            XCTAssertFalse(error.userMessage.contains("test-key-not-real"))
        }
    }
}
