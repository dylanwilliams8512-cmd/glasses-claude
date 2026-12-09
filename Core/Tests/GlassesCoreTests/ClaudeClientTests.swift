import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import GlassesCore

final class ClaudeClientTests: XCTestCase {
    private func client(_ config: ClaudeConfig = Fixtures.config, sleeps: Recorder? = nil) -> ClaudeClient {
        ClaudeClient(config: config, session: StubURLProtocol.session()) { seconds in
            sleeps?.log("sleep:\(seconds)")
        }
    }

    func testSuccessfulAskSendsImageAndQuestion() async throws {
        StubURLProtocol.reset([.init(status: 200, body: Fixtures.success())])
        let answer = try await client().ask(question: "What is this?", image: Fixtures.image, silent: false)
        XCTAssertEqual(answer.text, "That's a ceiling fan.")

        XCTAssertEqual(StubURLProtocol.requests.count, 1)
        let sent = try XCTUnwrap(StubURLProtocol.requests.first)
        XCTAssertEqual(sent.value(forHTTPHeaderField: "x-api-key"), "test-key-not-real")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(StubURLProtocol.bodies.first)) as? [String: Any])
        let content = try XCTUnwrap((body["messages"] as? [[String: Any]])?.first?["content"] as? [[String: Any]])
        XCTAssertEqual(content.count, 2)
    }

    func testMissingKeyFailsWithoutNetwork() async {
        StubURLProtocol.reset([])
        do {
            _ = try await client(ClaudeConfig(apiKey: "  ")).ask(question: "q", image: nil, silent: false)
            XCTFail("expected missingAPIKey")
        } catch {
            XCTAssertEqual(error as? ClaudeError, .missingAPIKey)
        }
        XCTAssertTrue(StubURLProtocol.requests.isEmpty)
    }

    func testRetriesOverloadedThenSucceeds() async throws {
        let sleeps = Recorder()
        StubURLProtocol.reset([
            .init(status: 529, body: Fixtures.error(type: "overloaded_error", message: "Overloaded")),
            .init(status: 429, body: Fixtures.error(type: "rate_limit_error", message: "slow down"), headers: ["retry-after": "3"]),
            .init(status: 200, body: Fixtures.success(text: "Got it.")),
        ])
        let answer = try await client(sleeps: sleeps).ask(question: "q", image: nil, silent: false)
        XCTAssertEqual(answer.text, "Got it.")
        XCTAssertEqual(StubURLProtocol.requests.count, 3)
        XCTAssertEqual(sleeps.events, ["sleep:1.0", "sleep:3.0"])
    }

    func testGivesUpAfterMaxRetries() async {
        StubURLProtocol.reset(Array(repeating: .init(status: 500, body: Fixtures.error(type: "api_error", message: "boom")), count: 5))
        do {
            _ = try await client(sleeps: Recorder()).ask(question: "q", image: nil, silent: false)
            XCTFail("expected http error")
        } catch {
            XCTAssertEqual(error as? ClaudeError, .http(status: 500, type: "api_error", message: "boom"))
        }
        XCTAssertEqual(StubURLProtocol.requests.count, 3, "1 try + 2 retries")
    }

    func testDoesNotRetryBadRequest() async {
        StubURLProtocol.reset([.init(status: 400, body: Fixtures.error(type: "invalid_request_error", message: "bad"))])
        do {
            _ = try await client().ask(question: "q", image: nil, silent: false)
            XCTFail("expected http error")
        } catch {
            XCTAssertEqual(error as? ClaudeError, .http(status: 400, type: "invalid_request_error", message: "bad"))
        }
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
    }
}
