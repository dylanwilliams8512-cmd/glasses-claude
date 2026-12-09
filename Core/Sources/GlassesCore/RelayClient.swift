import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// Default brain: sends the photo + question to the relay on Dylan's PC (server/relay.mjs),
// which runs headless Claude Code on his claude.ai subscription. No API key, no per-question bill.

/// Errors that carry a short line safe to show on screen or speak aloud.
public protocol UserFacingError: Error {
    var userMessage: String { get }
}

extension ClaudeError: UserFacingError {}

public struct RelayConfig: Sendable, Equatable {
    /// e.g. http://100.x.y.z:8787 (the PC's Tailscale address)
    public var baseURL: URL
    /// Shared secret printed by `node relay.mjs --new-token`. Stored in the iOS Keychain by the app.
    public var token: String
    public var timeout: TimeInterval

    public init(baseURL: URL, token: String, timeout: TimeInterval = 120) {
        self.baseURL = baseURL
        self.token = token
        self.timeout = timeout
    }
}

public enum RelayError: Error, Equatable, Sendable, UserFacingError {
    case missingSetup
    case unauthorized
    case busy
    case claudeFailed(String?)
    case timedOut
    case http(Int)
    case unreachable
    case badReply

    public var userMessage: String {
        switch self {
        case .missingSetup: return "Relay not set up. Add the PC address and token in Settings."
        case .unauthorized: return "The relay rejected the token."
        case .busy: return "Still working on the last question."
        case .claudeFailed: return "Claude couldn't answer that one. Try again."
        case .timedOut: return "Claude took too long. Try again."
        case .http(let status): return "Relay error (\(status))."
        case .unreachable: return "Can't reach the PC. Check it's on and Tailscale is connected."
        case .badReply: return "Couldn't read the relay's reply."
        }
    }
}

public enum RelayRequestBuilder {
    public static func urlRequest(question: String, image: ImageInput?, silent: Bool, config: RelayConfig) throws -> URLRequest {
        var request = URLRequest(url: config.baseURL.appendingPathComponent("ask"))
        request.httpMethod = "POST"
        request.timeoutInterval = config.timeout
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue("Bearer \(config.token)", forHTTPHeaderField: "authorization")

        var body: [String: Any] = ["question": question, "mode": silent ? "silent" : "voice"]
        if let image {
            body["image"] = ["mediaType": image.mediaType, "data": image.data.base64EncodedString()]
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return request
    }

    public static func parse(status: Int, data: Data) throws -> ClaudeAnswer {
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        switch status {
        case 200:
            guard let text = (object?["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
                throw RelayError.badReply
            }
            return ClaudeAnswer(text: text, model: nil, inputTokens: 0, outputTokens: 0)
        case 401: throw RelayError.unauthorized
        case 429: throw RelayError.busy
        case 502: throw RelayError.claudeFailed(object?["message"] as? String)
        case 504: throw RelayError.timedOut
        default: throw RelayError.http(status)
        }
    }
}

public final class RelayClient: ClaudeAsking, @unchecked Sendable {
    private let config: RelayConfig
    private let session: URLSession

    public init(config: RelayConfig, session: URLSession = .shared) {
        self.config = config
        self.session = session
    }

    public func ask(question: String, image: ImageInput?, silent: Bool) async throws -> ClaudeAnswer {
        guard !config.token.isEmpty, config.baseURL.host != nil else { throw RelayError.missingSetup }
        let request = try RelayRequestBuilder.urlRequest(question: question, image: image, silent: silent, config: config)
        let (data, status) = try await send(request)
        return try RelayRequestBuilder.parse(status: status, data: data)
    }

    private func send(_ request: URLRequest) async throws -> (Data, Int) {
        try await withCheckedThrowingContinuation { continuation in
            session.dataTask(with: request) { data, response, error in
                if let error = error as? URLError, error.code == .timedOut {
                    continuation.resume(throwing: RelayError.timedOut)
                } else if error != nil {
                    continuation.resume(throwing: RelayError.unreachable)
                } else if let http = response as? HTTPURLResponse {
                    continuation.resume(returning: (data ?? Data(), http.statusCode))
                } else {
                    continuation.resume(throwing: RelayError.unreachable)
                }
            }.resume()
        }
    }
}
