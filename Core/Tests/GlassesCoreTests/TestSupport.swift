import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import GlassesCore

/// Intercepts URLSession traffic so the client can be tested without the network or a key.
final class StubURLProtocol: URLProtocol {
    struct Reply {
        let status: Int
        let body: Data
        var headers: [String: String] = [:]
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var queue: [Reply] = []
    nonisolated(unsafe) private static var captured: [URLRequest] = []
    nonisolated(unsafe) private static var capturedBodies: [Data] = []

    static func reset(_ replies: [Reply]) {
        lock.lock(); defer { lock.unlock() }
        queue = replies
        captured = []
        capturedBodies = []
    }

    static var requests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return captured }
    static var bodies: [Data] { lock.lock(); defer { lock.unlock() }; return capturedBodies }

    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self.captured.append(request)
        Self.capturedBodies.append(Self.readBody(request))
        let reply = Self.queue.isEmpty ? Reply(status: 500, body: Data()) : Self.queue.removeFirst()
        Self.lock.unlock()

        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    // URLSession moves httpBody into a stream before it reaches a URLProtocol.
    private static func readBody(_ request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open(); defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }
}

enum Fixtures {
    static func json(_ object: [String: Any]) -> Data {
        try! JSONSerialization.data(withJSONObject: object)
    }

    static func success(text: String = "That's a ceiling fan.", model: String = "claude-opus-5-5") -> Data {
        json([
            "id": "msg_test",
            "type": "message",
            "role": "assistant",
            "model": model,
            "content": [
                ["type": "thinking", "thinking": "", "signature": "sig"],
                ["type": "text", "text": text],
            ],
            "stop_reason": "end_turn",
            "usage": ["input_tokens": 1500, "output_tokens": 120],
        ])
    }

    static func error(type: String, message: String) -> Data {
        json(["type": "error", "error": ["type": type, "message": message]])
    }

    static let image = ImageInput(data: Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10]), mediaType: "image/jpeg")
    static let config = ClaudeConfig(apiKey: "test-key-not-real")
}

// MARK: - Pipeline fakes

final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [String] = []
    func log(_ event: String) { lock.lock(); _events.append(event); lock.unlock() }
    var events: [String] { lock.lock(); defer { lock.unlock() }; return _events }
}

struct FakeCamera: PhotoCapturing {
    let recorder: Recorder
    var error: Error?
    func capturePhoto() async throws -> ImageInput {
        recorder.log("photo")
        if let error { throw error }
        return Fixtures.image
    }
}

struct FakeListener: QuestionListening {
    let recorder: Recorder
    var question = "What is this?"
    func listenForQuestion() async throws -> String {
        recorder.log("listen")
        return question
    }
}

struct FakeClaude: ClaudeAsking {
    let recorder: Recorder
    var result: Result<ClaudeAnswer, ClaudeError> = .success(ClaudeAnswer(text: "A ceiling fan.", model: "claude-opus-5-5", inputTokens: 1500, outputTokens: 40))
    var delayNanos: UInt64 = 0
    func ask(question: String, image: ImageInput?, silent: Bool) async throws -> ClaudeAnswer {
        recorder.log("claude:\(question):silent=\(silent):image=\(image != nil)")
        if delayNanos > 0 { try? await Task.sleep(nanoseconds: delayNanos) }
        return try result.get()
    }
}

struct FakeSpeaker: AnswerSpeaking {
    let recorder: Recorder
    func speak(_ text: String, volume: Float) async throws {
        recorder.log("speak:\(text):\(volume)")
    }
}

struct FakeDisplay: AnswerDisplaying {
    let recorder: Recorder
    func show(_ text: String) async {
        recorder.log("show:\(text)")
    }
}
