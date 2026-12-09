import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// Raw HTTP client for the Claude Messages API. Swift has no official Anthropic SDK,
// so this follows the documented REST shape (POST /v1/messages).

public struct ClaudeConfig: Sendable, Equatable {
    public static let defaultModel = "claude-opus-5-5"
    public static let apiVersion = "2026-10-21"
    public static let fallbackBeta = "server-side-fallback-2026-07-01"
    public static let messagesURL = URL(string: "https://api.anthropic.com/v1/messages")!

    /// Models that accept the server-side `fallbacks: "default"` form.
    static let fallbackModels: Set<String> = [
        "claude-opus-5-5", "claude-sonnet-5-5", "claude-opus-5", "claude-fable-5-2", "claude-fable-5-1",
    ]

    public var apiKey: String
    public var model: String
    /// low | medium | high | xhigh | max. Low keeps answers fast and cheap for glasses use.
    public var effort: String
    public var maxTokens: Int
    public var endpoint: URL
    public var maxRetries: Int

    public init(
        apiKey: String,
        model: String = ClaudeConfig.defaultModel,
        effort: String = "low",
        maxTokens: Int = 16000,
        endpoint: URL = ClaudeConfig.messagesURL,
        maxRetries: Int = 2
    ) {
        self.apiKey = apiKey
        self.model = model
        self.effort = effort
        self.maxTokens = maxTokens
        self.endpoint = endpoint
        self.maxRetries = maxRetries
    }

    var usesFallbacks: Bool { Self.fallbackModels.contains(model) }
}

public struct ImageInput: Sendable, Equatable {
    public let data: Data
    /// image/jpeg, image/png, image/gif or image/webp
    public let mediaType: String
    public init(data: Data, mediaType: String) {
        self.data = data
        self.mediaType = mediaType
    }
}

public struct ClaudeAnswer: Sendable, Equatable {
    public let text: String
    public let model: String?
    public let inputTokens: Int
    public let outputTokens: Int
    public init(text: String, model: String?, inputTokens: Int, outputTokens: Int) {
        self.text = text
        self.model = model
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
    }
}

public enum ClaudeError: Error, Equatable, Sendable {
    case missingAPIKey
    case http(status: Int, type: String?, message: String?)
    case refused(category: String?)
    case truncated(partial: String)
    case emptyResponse
    case decoding(String)
    case transport(String)

    /// Short line that's OK to show on a phone screen or speak aloud. Never includes the key.
    public var userMessage: String {
        switch self {
        case .missingAPIKey: return "No API key set. Add one in Settings."
        case .http(let status, _, _) where status == 401: return "The API key was rejected."
        case .http(let status, _, _) where status == 429: return "Rate limited. Try again in a moment."
        case .http(let status, _, _) where status >= 500: return "Claude's servers are having trouble. Try again."
        case .http(let status, _, let message): return "Request failed (\(status)). \(message ?? "")"
        case .refused: return "Claude declined to answer that one."
        case .truncated(let partial): return partial.isEmpty ? "The answer got cut off." : partial
        case .emptyResponse: return "Claude sent back an empty answer."
        case .decoding: return "Couldn't read Claude's reply."
        case .transport: return "No connection to Claude."
        }
    }
}

public enum ClaudeRequestBuilder {
    public static let voicePrompt = """
    You are Claude, answering through smart glasses. The photo shows what the wearer is looking at right now. \
    Your reply is read aloud through small open-ear speakers, so answer in one to three short spoken sentences. \
    Plain words only: no markdown, lists, or symbols that sound wrong when read aloud. \
    If the photo doesn't show enough to answer, say briefly what you'd need.
    """

    public static let silentPrompt = """
    You are Claude, answering through smart glasses. The photo shows what the wearer is looking at right now. \
    Your reply appears on a small phone screen, so answer in at most two short sentences with no markdown. \
    If the photo doesn't show enough to answer, say briefly what you'd need.
    """

    public static func body(question: String, image: ImageInput?, config: ClaudeConfig, silent: Bool) throws -> Data {
        var content: [[String: Any]] = []
        if let image {
            content.append([
                "type": "image",
                "source": [
                    "type": "base64",
                    "media_type": image.mediaType,
                    "data": image.data.base64EncodedString(),
                ],
            ])
        }
        content.append(["type": "text", "text": question])

        var body: [String: Any] = [
            "model": config.model,
            "max_tokens": config.maxTokens,
            "system": silent ? silentPrompt : voicePrompt,
            "messages": [["role": "user", "content": content]],
            "output_config": ["effort": config.effort],
        ]
        if config.usesFallbacks {
            body["fallbacks"] = "default"
        }
        return try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    }

    public static func urlRequest(question: String, image: ImageInput?, config: ClaudeConfig, silent: Bool) throws -> URLRequest {
        var request = URLRequest(url: config.endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 120
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue(config.apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue(ClaudeConfig.apiVersion, forHTTPHeaderField: "anthropic-version")
        if config.usesFallbacks {
            request.setValue(ClaudeConfig.fallbackBeta, forHTTPHeaderField: "anthropic-beta")
        }
        request.httpBody = try body(question: question, image: image, config: config, silent: silent)
        return request
    }
}

public enum ClaudeResponseParser {
    public static func parse(status: Int, data: Data) throws -> ClaudeAnswer {
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]

        guard (200..<300).contains(status) else {
            let error = object?["error"] as? [String: Any]
            throw ClaudeError.http(status: status, type: error?["type"] as? String, message: error?["message"] as? String)
        }
        guard let object else { throw ClaudeError.decoding("response was not a JSON object") }

        // Thinking blocks come first on current models; only text blocks are the answer.
        let blocks = object["content"] as? [[String: Any]] ?? []
        let text = blocks
            .filter { ($0["type"] as? String) == "text" }
            .compactMap { $0["text"] as? String }
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)

        switch object["stop_reason"] as? String {
        case "refusal":
            let details = object["stop_details"] as? [String: Any]
            throw ClaudeError.refused(category: details?["category"] as? String)
        case "max_tokens":
            throw ClaudeError.truncated(partial: text)
        default:
            break
        }
        guard !text.isEmpty else { throw ClaudeError.emptyResponse }

        let usage = object["usage"] as? [String: Any]
        return ClaudeAnswer(
            text: text,
            model: object["model"] as? String,
            inputTokens: usage?["input_tokens"] as? Int ?? 0,
            outputTokens: usage?["output_tokens"] as? Int ?? 0
        )
    }
}

public protocol ClaudeAsking: Sendable {
    func ask(question: String, image: ImageInput?, silent: Bool) async throws -> ClaudeAnswer
}

public final class ClaudeClient: ClaudeAsking, @unchecked Sendable {
    public typealias Sleeper = @Sendable (Double) async -> Void

    private let config: ClaudeConfig
    private let session: URLSession
    private let sleep: Sleeper

    public init(config: ClaudeConfig, session: URLSession = .shared, sleep: @escaping Sleeper = { seconds in
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }) {
        self.config = config
        self.session = session
        self.sleep = sleep
    }

    public func ask(question: String, image: ImageInput?, silent: Bool) async throws -> ClaudeAnswer {
        guard !config.apiKey.trimmingCharacters(in: .whitespaces).isEmpty else { throw ClaudeError.missingAPIKey }
        let request = try ClaudeRequestBuilder.urlRequest(question: question, image: image, config: config, silent: silent)

        var attempt = 0
        while true {
            let (data, response) = try await send(request)
            let status = response.statusCode
            if Self.isRetryable(status), attempt < config.maxRetries {
                attempt += 1
                let retryAfter = response.value(forHTTPHeaderField: "retry-after").flatMap(Double.init)
                await sleep(min(retryAfter ?? Double(attempt), 10))
                continue
            }
            return try ClaudeResponseParser.parse(status: status, data: data)
        }
    }

    static func isRetryable(_ status: Int) -> Bool {
        status == 408 || status == 409 || status == 429 || status >= 500
    }

    // Callback-based dataTask keeps this portable to Linux FoundationNetworking.
    private func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await withCheckedThrowingContinuation { continuation in
            let task = session.dataTask(with: request) { data, response, error in
                if let error {
                    continuation.resume(throwing: ClaudeError.transport(error.localizedDescription))
                } else if let http = response as? HTTPURLResponse {
                    continuation.resume(returning: (data ?? Data(), http))
                } else {
                    continuation.resume(throwing: ClaudeError.transport("no HTTP response"))
                }
            }
            task.resume()
        }
    }
}
