import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import GlassesCore

final class RelayClientTests: XCTestCase {
    private let config = RelayConfig(baseURL: URL(string: "http://100.64.0.1:8787")!, token: "relay-token-not-real-aaaaaaaa")

    private func json(_ object: [String: Any]) -> Data { Fixtures.json(object) }

    func testRequestShapeMatchesRelay() throws {
        let request = try RelayRequestBuilder.urlRequest(question: "What is it?", image: Fixtures.image, silent: true, config: config)
        XCTAssertEqual(request.url?.absoluteString, "http://100.64.0.1:8787/ask")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "authorization"), "Bearer relay-token-not-real-aaaaaaaa")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(body["question"] as? String, "What is it?")
        XCTAssertEqual(body["mode"] as? String, "silent")
        let image = try XCTUnwrap(body["image"] as? [String: Any])
        XCTAssertEqual(image["mediaType"] as? String, "image/jpeg")
        XCTAssertEqual(image["data"] as? String, Fixtures.image.data.base64EncodedString())
    }

    func testVoiceModeAndNoImage() throws {
        let request = try RelayRequestBuilder.urlRequest(question: "hi", image: nil, silent: false, config: config)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(body["mode"] as? String, "voice")
        XCTAssertNil(body["image"])
    }

    func testStatusMapping() {
        XCTAssertEqual(try RelayRequestBuilder.parse(status: 200, data: json(["text": " White. ", "ms": 3848])).text, "White.")
        let cases: [(Int, Data, RelayError)] = [
            (200, json(["text": ""]), .badReply),
            (401, json(["error": "unauthorized"]), .unauthorized),
            (429, json(["error": "busy"]), .busy),
            (502, json(["error": "claude_failed", "message": "Not logged in"]), .claudeFailed("Not logged in")),
            (504, json(["error": "claude_timeout"]), .timedOut),
            (400, json(["error": "bad_question"]), .http(400)),
        ]
        for (status, data, expected) in cases {
            XCTAssertThrowsError(try RelayRequestBuilder.parse(status: status, data: data), "status \(status)") { error in
                XCTAssertEqual(error as? RelayError, expected)
            }
        }
    }

    func testAskOverStubbedNetwork() async throws {
        StubURLProtocol.reset([.init(status: 200, body: json(["text": "A ceiling fan.", "ms": 4000]))])
        let client = RelayClient(config: config, session: StubURLProtocol.session())
        let answer = try await client.ask(question: "What is this?", image: Fixtures.image, silent: false)
        XCTAssertEqual(answer.text, "A ceiling fan.")
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
        XCTAssertEqual(StubURLProtocol.requests.first?.value(forHTTPHeaderField: "authorization"), "Bearer relay-token-not-real-aaaaaaaa")
    }

    func testMissingTokenFailsBeforeNetwork() async {
        StubURLProtocol.reset([])
        let client = RelayClient(config: RelayConfig(baseURL: config.baseURL, token: ""), session: StubURLProtocol.session())
        do {
            _ = try await client.ask(question: "q", image: nil, silent: false)
            XCTFail("expected missingSetup")
        } catch {
            XCTAssertEqual(error as? RelayError, .missingSetup)
        }
        XCTAssertTrue(StubURLProtocol.requests.isEmpty)
    }

    /// Real relay + real Claude Code. Skipped unless RELAY_URL and RELAY_TOKEN are set.
    func testLiveRelayFullPipeline() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let url = env["RELAY_URL"].flatMap(URL.init(string:)), let token = env["RELAY_TOKEN"], !token.isEmpty else {
            throw XCTSkip("live relay test disabled (set RELAY_URL and RELAY_TOKEN)")
        }
        let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII="))
        struct PNGCamera: PhotoCapturing {
            let data: Data
            func capturePhoto() async throws -> ImageInput { ImageInput(data: data, mediaType: "image/png") }
        }
        let r = Recorder()
        let p = AskPipeline(
            camera: PNGCamera(data: png),
            listener: FakeListener(recorder: r, question: "What color is this image? One word."),
            claude: RelayClient(config: RelayConfig(baseURL: url, token: token)),
            speaker: FakeSpeaker(recorder: r),
            display: FakeDisplay(recorder: r)
        )
        let started = Date()
        let outcome = await p.run(.voice)
        guard case .answered(let answer) = outcome else { return XCTFail("expected answer, got \(outcome)") }
        print("LIVE RELAY ANSWER: \(answer.text) in \(String(format: "%.1f", Date().timeIntervalSince(started)))s")
        XCTAssertTrue(answer.text.lowercased().contains("white"))
        XCTAssertTrue(r.events.last?.hasPrefix("speak:") ?? false)
    }

    func testPipelineShowsRelayErrorsFriendly() async {
        StubURLProtocol.reset([.init(status: 401, body: json(["error": "unauthorized"]))])
        let r = Recorder()
        let p = AskPipeline(
            camera: FakeCamera(recorder: r),
            listener: FakeListener(recorder: r),
            claude: RelayClient(config: config, session: StubURLProtocol.session()),
            speaker: FakeSpeaker(recorder: r),
            display: FakeDisplay(recorder: r)
        )
        let outcome = await p.run(.voice)
        XCTAssertEqual(outcome, .failed("The relay rejected the token."))
    }
}
