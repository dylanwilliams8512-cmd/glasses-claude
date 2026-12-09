import Foundation

// The capture -> Claude -> speak-back loop, written against protocols so every stage
// can be faked in tests. The iOS app supplies real adapters (Meta DAT camera, AVFoundation
// mic + speech recognition, AVSpeechSynthesizer).

/// Takes one photo from the glasses.
public protocol PhotoCapturing: Sendable {
    func capturePhoto() async throws -> ImageInput
}

/// Turns on the glasses mic, records the spoken question, transcribes it, and releases the mic.
public protocol QuestionListening: Sendable {
    func listenForQuestion() async throws -> String
}

/// Speaks text through the glasses speakers. Volume 0...1.
public protocol AnswerSpeaking: Sendable {
    func speak(_ text: String, volume: Float) async throws
}

/// Shows text on the phone screen.
public protocol AnswerDisplaying: Sendable {
    func show(_ text: String) async
}

public enum AskMode: Sendable, Equatable {
    /// Spoken question through the glasses mic, spoken answer at normal volume.
    case voice
    /// No mic. Fixed or typed question; answer on screen, optionally whispered.
    case silent(question: String, whisper: Bool)

    public static let defaultSilentQuestion = "What am I looking at?"
    public static let whisperVolume: Float = 0.25

    var isSilent: Bool {
        if case .silent = self { return true }
        return false
    }
}

public enum PipelineStage: String, Sendable, Equatable {
    case idle, capturing, listening, thinking, speaking
}

public enum AskOutcome: Sendable, Equatable {
    case answered(ClaudeAnswer)
    case busy
    case failed(String)
}

public actor AskPipeline {
    private let camera: PhotoCapturing
    private let listener: QuestionListening
    private let claude: ClaudeAsking
    private let speaker: AnswerSpeaking
    private let display: AnswerDisplaying
    private let onStage: @Sendable (PipelineStage) -> Void

    public private(set) var stage: PipelineStage = .idle

    public init(
        camera: PhotoCapturing,
        listener: QuestionListening,
        claude: ClaudeAsking,
        speaker: AnswerSpeaking,
        display: AnswerDisplaying,
        onStage: @escaping @Sendable (PipelineStage) -> Void = { _ in }
    ) {
        self.camera = camera
        self.listener = listener
        self.claude = claude
        self.speaker = speaker
        self.display = display
        self.onStage = onStage
    }

    /// One full ask. A trigger while a run is in progress returns `.busy` and changes nothing.
    public func run(_ mode: AskMode) async -> AskOutcome {
        guard stage == .idle else { return .busy }
        defer { setStage(.idle) }

        do {
            // Photo FIRST, before the mic goes to Bluetooth HFP: Meta's SDK drops still photos
            // while the glasses mic is on HFP (meta-wearables-dat-ios issue #260).
            setStage(.capturing)
            let photo = try await camera.capturePhoto()

            let question: String
            switch mode {
            case .voice:
                setStage(.listening)
                question = try await listener.listenForQuestion()
            case .silent(let typed, _):
                question = typed
            }
            let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                let message = "Didn't catch a question."
                await display.show(message)
                return .failed(message)
            }

            setStage(.thinking)
            let answer = try await claude.ask(question: trimmed, image: photo, silent: mode.isSilent)
            await display.show(answer.text)

            switch mode {
            case .voice:
                setStage(.speaking)
                try await speaker.speak(answer.text, volume: 1.0)
            case .silent(_, let whisper) where whisper:
                setStage(.speaking)
                try await speaker.speak(answer.text, volume: AskMode.whisperVolume)
            case .silent:
                break
            }
            return .answered(answer)
        } catch {
            let message = (error as? UserFacingError)?.userMessage ?? "Something broke: \(error.localizedDescription)"
            await display.show(message)
            return .failed(message)
        }
    }

    private func setStage(_ new: PipelineStage) {
        stage = new
        onStage(new)
    }
}
